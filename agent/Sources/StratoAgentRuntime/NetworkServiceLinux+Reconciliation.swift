import Foundation
import Logging
import StratoShared
import StratoAgentCore

#if os(Linux)
import NIOPosix
import SwiftOVN
#endif

// MARK: - L3 Network Reconciliation (issue #342)

extension NetworkServiceLinux {
    /// Converge this host's OVN L3 topology (per-project routers, router ports,
    /// SNAT uplinks) toward the control plane's desired network set. Delegates
    /// the diff to the pure `NetworkReconciler`, driving the OVSDB side effects
    /// through `self` as the actuator. No-op until the service is connected.
    ///
    /// `authoritative: false` means another agent (the site's network
    /// controller) authors the shared NB this agent writes its ports to
    /// (issue #343): topology is left entirely alone — reconciling here, even
    /// with an empty list, would tear down the controller's objects.
    ///
    /// `networkController` is this controller's tenure (STR-378); topology is
    /// written only after claiming the NB for it, and only inside a fence that
    /// rejects the writes once a successor claims a newer one. Nil writes
    /// unfenced.
    func reconcileNetworks(
        _ networks: [DesiredNetworkState], authoritative: Bool, networkController: NetworkControllerTenure?,
        securityGroups: [DesiredSecurityGroup]?, portMemberships: [DesiredPortMembership],
        metadataNetworks: [UUID]?, resolverNetworks: [ResolverNetworkConfig]?,
        dnsZones: [DesiredDNSZone]?, siteUplink: DesiredSiteUplink?
    ) async -> NetworkReconcileOutcome {
        do {
            for network in networks { try network.validateProtocol() }
            for group in securityGroups ?? [] { try group.validateProtocol() }
            for zone in dnsZones ?? [] { try zone.validateProtocol() }
            try siteUplink?.validateProtocol()
        } catch {
            logger.error("Invalid network desired state; skipping reconciliation")
            return .noOpinion
        }
        // Drain the old writer before changing tenure or replacing placements.
        await stopBackendWatch()
        lastObservedLoadBalancers = nil
        self.siteUplink = await acceptedUplink(siteUplink, networks: networks, authoritative: authoritative)
        topologyAuthority = authoritative
        topologyEpoch = authoritative ? networkController?.epoch : nil
        uplinkPortNames = Dictionary(
            networks.filter(\.externalAccess).map {
                (validatedProtocolUUID($0.networkID), OVNNaming.externalRouterPortName(routerKey: $0.routerKey))
            }, uniquingKeysWith: { first, _ in first })

        // Advance replay protection before any fallible await. A partially
        // applied generation N+1 must still make a delayed generation N stale,
        // while the separate observed cursor remains at the last full success.
        var current: [DesiredNetworkState] = []
        var stale: [DesiredNetworkState] = []
        if authoritative {
            for network in networks {
                guard
                    networkGenerationLedger.accept(
                        networkID: validatedProtocolUUID(network.networkID), generation: network.generation)
                else {
                    logger.debug(
                        "Skipping stale network desired state",
                        metadata: [
                            "network": .string(network.name),
                            "generation": .stringConvertible(network.generation),
                            "accepted": .stringConvertible(
                                networkGenerationLedger.acceptedGeneration(
                                    for: validatedProtocolUUID(network.networkID))
                                    ?? 0),
                        ])
                    stale.append(network)
                    continue
                }
                current.append(network)
            }
        }

        #if os(Linux)
        guard isConnected else {
            await protectResolverPorts()
            // Removing the process for an explicitly empty host-local resolver
            // set does not require a connection to OVN/OVS. Drain its DNS even
            // if the host-side network feet cannot yet be removed.
            if resolverNetworks?.isEmpty == true {
                await resolverSupervisor?.reconcile(ResolverRenderRequest(networks: []))
            }
            logger.debug("Network service not connected; skipping network reconciliation")
            let reason = NetworkError.notConnected("OVN/OVS connections are unavailable")
            return NetworkReconcileOutcome(
                networks: authoritative
                    ? current.map { failedNetworkObservation($0, error: reason) } : nil,
                securityGroups: authoritative
                    ? securityGroups?.map { failedSecurityGroupObservation($0, error: reason) } : nil,
                portMemberships: portMemberships.compactMap {
                    failedMembershipObservation($0, error: reason)
                })
        }
        #endif

        // This host's connection to the outside network, for the same reason
        // before the authority guard: every host needs one.
        #if os(Linux)
        await reconcileHostUplink()
        await reconcileTranslator()
        #endif

        // The chassis half of the link-local services — instance metadata
        // (STR-49) and the network's resolver (STR-40) — converged before the
        // authority guard because it is per-host state this agent owns even when
        // it may not author topology, the `portMemberships` pattern. A sited
        // non-controller agent gets an empty `networks` list by design, yet its
        // guests need those addresses materialized locally just the same, so the
        // input is its own workloads' NIC specs.
        await reconcileChassisServicePorts(metadataNetworks)

        // The resolver's own host-namespace feet and the CoreDNS that binds
        // them, converged here for the chassis ports' reason and immediately
        // after them. Also before the authority guard — a resolver serves the
        // guests on *this* host, so it runs wherever they do. It does not
        // depend on the chassis namespace above: since ADR 0008 the two
        // services have separate ports and separate namespaces.
        await reconcileResolvers(resolverNetworks, dnsZones: dnsZones)

        guard authoritative else {
            stopGatewayWatch()
            await stopBackendWatch()
            lastObservedLoadBalancers = nil
            logger.debug("Not the site's network topology authority; skipping network reconciliation")
            // Membership is per-VM state this host owns even without topology
            // authority — its ports join the port groups the site's
            // controller authors (the LSP-binding pattern, issue #343).
            let memberships = await SecurityGroupReconciler.reconcileMembership(
                memberships: portMemberships, actuator: self, logger: logger)
            return NetworkReconcileOutcome(
                networks: nil, securityGroups: nil, portMemberships: memberships)
        }

        // Topology authorship is fenced to this controller's tenure (STR-378):
        // claim the epoch first, then make every topology write carry it, so a
        // successor that claims a newer epoch mid-pass makes the rest of this
        // pass's writes fail instead of tearing down the successor's objects.
        let pass: AuthoritativeTopologyPass
        switch await admitTopologyWriter(networkController) {
        case .unfenced:
            pass = await withSharedPassReads {
                await reconcileAuthoritativeTopology(
                    current: current, stale: stale, securityGroups: securityGroups, dnsZones: dnsZones)
            }
        case .fenced(let epoch):
            pass = await withTopologyFence(epoch) {
                await withSharedPassReads {
                    await reconcileAuthoritativeTopology(
                        current: current, stale: stale, securityGroups: securityGroups, dnsZones: dnsZones)
                }
            }
        case .refused(let failure):
            // Not this agent's database to write this pass: no topology, DHCP,
            // DNS, security-group or ACL writes. Every network and group is
            // reported failed at its desired generation, which keeps their
            // last converged generation in place.
            await stopBackendWatch()
            lastObservedLoadBalancers = nil
            pass = AuthoritativeTopologyPass(
                networkFailures: [failure],
                observedSecurityGroups: securityGroups?.map {
                    failedSecurityGroupObservation($0, failure: failure)
                })
        }
        let networkFailures = pass.networkFailures
        let observedSecurityGroups = pass.observedSecurityGroups

        let observedMemberships = await SecurityGroupReconciler.reconcileMembership(
            memberships: portMemberships, actuator: self, logger: logger)

        var observedNetworks = observeNetworks(current, failures: networkFailures)
        for (index, network) in current.enumerated() {
            observedNetworks[index].optionalUplinkSwitch = pass.uplinkSwitches[network.routerKey]
        }
        return NetworkReconcileOutcome(
            networks: observedNetworks,
            securityGroups: observedSecurityGroups,
            portMemberships: observedMemberships)
    }

    /// Report each reconciled network: failed when any step attributed to it
    /// (or to every network) failed this pass, otherwise active at the
    /// generation just applied. Only the active branch advances the ledger's
    /// observed cursor, so a failed pass — a teardown whose target is still
    /// present included (STR-377) — keeps reporting the last known-good
    /// generation.
    func observeNetworks(
        _ current: [DesiredNetworkState], failures networkFailures: [ReconcileStepFailure]
    ) -> [ObservedNetworkState] {
        current.map { network in
            let failure = networkFailures.first { failure in
                failure.affectedNetworkIds?.contains(validatedProtocolUUID(network.networkID)) ?? true
            }
            if let failure {
                return failedNetworkObservation(network, failure: failure)
            } else {
                // Stamp only after every topology/DHCP/NACL write completed.
                // Equal generations still re-drive level-triggered side state.
                networkGenerationLedger.recordObserved(
                    networkID: validatedProtocolUUID(network.networkID), generation: network.generation)
                return ObservedNetworkState(
                    id: validatedProtocolUUID(network.networkID),
                    observedGeneration: network.generation,
                    status: .active)
            }
        }
    }

    func observedLoadBalancers() async -> [ObservedLoadBalancerState]? {
        lastObservedLoadBalancers
    }

    private func observedClassification(
        _ classification: FailureClassification
    ) -> ObservedFailureClassification {
        switch classification {
        case .permanent: .permanent
        case .blocked, .waitingOnDependency: .blocked
        case .transient: .transient
        }
    }

    private func failedNetworkObservation(
        _ network: DesiredNetworkState,
        failure: ReconcileStepFailure
    ) -> ObservedNetworkState {
        ObservedNetworkState(
            id: validatedProtocolUUID(network.networkID),
            observedGeneration: networkGenerationLedger.observedGeneration(
                for: validatedProtocolUUID(network.networkID)),
            status: .error,
            lastError: failure.message,
            failedGeneration: network.generation,
            failureClassification: observedClassification(failure.classification))
    }

    private func failedNetworkObservation(
        _ network: DesiredNetworkState,
        error: any Error
    ) -> ObservedNetworkState {
        failedNetworkObservation(
            network,
            failure: ReconcileStepFailure(
                message: error.localizedDescription,
                classification: (error as? any ClassifiableError)?.failureClassification ?? .transient))
    }

    private func failedSecurityGroupObservation(
        _ group: DesiredSecurityGroup,
        error: any Error
    ) -> ObservedSecurityGroupState {
        let classification = (error as? any ClassifiableError)?.failureClassification ?? .transient
        return ObservedSecurityGroupState(
            id: validatedProtocolUUID(group.id),
            observedGeneration: securityGroupGenerations[validatedProtocolUUID(group.id)] ?? 0,
            status: .error,
            lastError: error.localizedDescription,
            failedGeneration: group.generation,
            failureClassification: observedClassification(classification))
    }

    private func failedMembershipObservation(
        _ membership: DesiredPortMembership,
        error: any Error
    ) -> ObservedPortMembershipState? {
        guard let interfaceId = membership.interfaceId,
            let securityGroupIds = membership.securityGroupIds
        else { return nil }
        let classification = (error as? any ClassifiableError)?.failureClassification ?? .transient
        return ObservedPortMembershipState(
            interfaceId: interfaceId,
            portName: membership.portName,
            securityGroupIds: securityGroupIds.sorted { $0.uuidString < $1.uuidString },
            status: .error,
            lastError: error.localizedDescription,
            failureClassification: observedClassification(classification))
    }

    /// Converge this chassis's metadata namespaces toward `desired` — the
    /// networks this host runs a metadata-enabled NIC on (STR-49).
    ///
    /// Level-triggered like everything else here: create what's missing, remove
    /// what's no longer wanted. Nil means the control plane predates the field
    /// and has no opinion; converging an empty set against it would tear down
    /// every live namespace on a rollback, so nil touches nothing — the
    /// `dhcpEnabled` contract.
    ///
    /// Observation keys off external-ids rather than the `mdp` name prefix, so
    /// an operator's own internal ports on `br-int` are never candidates for
    /// removal.
    func reconcileResolvers(
        _ resolverNetworks: [ResolverNetworkConfig]?, dnsZones: [DesiredDNSZone]?
    ) async {
        #if os(Linux)
        guard let resolverNetworks else {
            await protectResolverPorts()
            return
        }
        guard let resolverSupervisor else {
            await protectResolverPorts()
            if !resolverNetworks.isEmpty {
                logger.debug(
                    "Networks want a resolver but this host has no usable CoreDNS; skipping",
                    metadata: ["networks": .stringConvertible(resolverNetworks.count)])
            }
            return
        }

        let ipv6 = ResolverSupervisionPolicy.supportsIPv6()
        var routes: [UUID: ObjectGatewayProxy.Route] = [:]
        for network in resolverNetworks {
            guard let gateway = network.objectGateway,
                let address = network.addresses.first(where: IPFamily.ipv4.matches)
            else { continue }
            routes[network.networkId] = ObjectGatewayProxy.Route(address: address, gateway: gateway)
        }
        // Before the interfaces, so that no guest gets there first.
        if resolverNetworks.isEmpty {
            await protectResolverPorts()
        } else {
            let rules = ResolverFirewallRules(
                objectStorage: routes.map {
                    .init(
                        interface: resolverHostInterfaceName(networkId: $0.uuidString), address: $1.address,
                        port: $1.gateway.port)
                })
            // Without the rules, nothing leads guests to the proxy.
            if await !changeResolverFirewall({ try await $0.install(rules.script) }) { routes = [:] }
        }

        // The host-namespace foot for each network, converged before the
        // process: CoreDNS binds these addresses, and `bind` naming one that
        // does not exist makes it refuse to start — for every network at once,
        // now that one process serves them all.
        let builtPorts = await reconcileResolverHostPorts(resolverNetworks)
        if resolverNetworks.isEmpty, !Self.hasResolverPorts() {
            await changeResolverFirewall { try await $0.remove() }
        }

        // Before the names, so that they lead to something.
        let served = await reconcileObjectGatewayProxy(routes)

        let zones = dnsZones ?? []
        let networks = resolverNetworks.map { network in
            CoreDNSZoneRenderer.Network(
                networkId: network.networkId,
                bindAddresses: ResolverSupervisionPolicy.bindable(
                    network.addresses, ipv6Available: ipv6),
                zones: zones.filter { $0.networkIds.values.contains { UUID(uuidString: $0) == network.networkId } },
                upstreams: network.upstreams,
                searchDomain: network.searchDomain,
                objectGatewayHost: served.contains(network.networkId) ? network.objectGateway?.host : nil,
                dns64: .init(networkID: network.networkId, site: siteUplink))
        }
        await resolverSupervisor.reconcile(
            ResolverRenderRequest(networks: networks), addressesAppeared: builtPorts)
        #endif
    }

    #if os(Linux)
    /// Keeps guests away from this host at resolver ports that are there already,
    /// also while OVN or CoreDNS isn't: an earlier agent process may have made them
    /// without rules.
    func protectResolverPorts() async {
        guard Self.hasResolverPorts() else { return }
        await changeResolverFirewall { try await $0.keep(orInstall: ResolverFirewallRules().script) }
    }

    /// Without the rules the resolvers still run: a host without `nft` would
    /// otherwise leave all its guests without names.
    ///
    /// Returns whether the change was made.
    @discardableResult
    private func changeResolverFirewall(_ change: (HostFirewall) async throws -> Void) async -> Bool {
        do {
            try await change(resolverFirewall)
            resolverFirewallFailure = nil
            return true
        } catch {
            guard resolverFirewallFailure != "\(error)" else { return false }
            resolverFirewallFailure = "\(error)"
            logger.error("Guests may be able to reach this host's services at their resolver's address: \(error)")
            return false
        }
    }

    private func reconcileObjectGatewayProxy(_ routes: [UUID: ObjectGatewayProxy.Route]) async -> Set<UUID> {
        if objectGatewayProxy == nil {
            guard !routes.isEmpty else { return [] }
            // Its own thread, so that guests moving much data don't slow the agent.
            objectGatewayProxy = ObjectGatewayProxy(
                group: MultiThreadedEventLoopGroup(numberOfThreads: 1), logger: logger)
        }
        return await objectGatewayProxy?.converge(routes) ?? []
    }

    /// Asks the kernel, because the ports carry traffic whether or not Open vSwitch
    /// answers. Also true when it can't tell.
    private static func hasResolverPorts() -> Bool {
        guard let interfaces = try? FileManager.default.contentsOfDirectory(atPath: "/sys/class/net") else {
            return true
        }
        return interfaces.contains(where: isResolverHostInterfaceName)
    }
    #endif

    /// Converge the host-namespace interface that terminates each network's
    /// resolver localport, plus its policy routing and rate limit. Returns
    /// whether it built one, so that there is a new address to bind.
    func reconcileResolverHostPorts(_ desired: [ResolverNetworkConfig]) async -> Bool {
        #if os(Linux)
        guard let ovsManager, let ipBinaryPath, let sysctlBinaryPath else { return false }
        let observed: [ObservedResolverHostPort]
        do {
            observed = try await observedResolverHostPorts(ovsManager, ipBinaryPath: ipBinaryPath)
        } catch {
            logger.error(
                "Could not read resolver host ports; skipping this pass",
                metadata: ["error": .string(error.localizedDescription)])
            return false
        }
        // The same addresses that CoreDNS is told to bind: on a host without IPv6
        // the setup of the other one fails, and would take the whole foot with it.
        let ipv6 = ResolverSupervisionPolicy.supportsIPv6()
        let wanted = Dictionary(
            desired.map {
                ($0.networkId, ResolverSupervisionPolicy.bindable($0.addresses, ipv6Available: ipv6))
            }, uniquingKeysWith: { first, _ in first })

        var limited = Set(
            observed.filter { $0.isIntact && wanted[$0.networkId] == $0.addresses }.map(\.interfaceName))
        var builtPort = false
        for action in ResolverHostPortReconciler.actions(desired: wanted, observed: observed) {
            switch action {
            case .realize(let networkId, let addresses):
                guard
                    let interface = await attemptResolverHostPortSetup(
                        networkId: networkId, addresses: addresses, ipBinaryPath: ipBinaryPath,
                        sysctlBinaryPath: sysctlBinaryPath)
                else { continue }
                builtPort = true
                limited.insert(interface)
            case .remove(let networkId, let interfaceName, let addresses):
                await removeResolverHostPort(
                    networkId: networkId, interfaceName: interfaceName, addresses: addresses,
                    ipBinaryPath: ipBinaryPath)
            }
        }
        let gatewayPorts = Dictionary(
            desired.compactMap { network in
                network.objectGateway.map {
                    (resolverHostInterfaceName(networkId: network.networkId.uuidString), $0.port)
                }
            }, uniquingKeysWith: { first, _ in first })
        await restoreResolverRateLimits(on: limited, gatewayPorts: gatewayPorts)
        return builtPort
        #else
        return false
        #endif
    }

    #if os(Linux)
    /// Put back the limits that Open vSwitch took away since they were set (see
    /// `IngressRateLimit.limitedDevices`), and try the ones again that could not
    /// be set. The ports themselves stay up.
    ///
    /// Connections to the S3 gateway, whose ports are `gatewayPorts`, aren't
    /// limited: a rate for DNS queries would make them crawl.
    func restoreResolverRateLimits(on interfaces: Set<String>, gatewayPorts: [String: Int] = [:]) async {
        guard let tcBinaryPath, linkLocalServiceRatePPS > 0, !interfaces.isEmpty else { return }
        let limited: Set<String>
        do {
            limited = try IngressRateLimit.limitedDevices(await run(tcBinaryPath, IngressRateLimit.query))
        } catch {
            logger.warning(
                "Could not read the rate limits of the resolver's ports; leaving them as they are",
                metadata: ["error": .string(error.localizedDescription)])
            return
        }
        // A limit that failed at its second command left the discipline behind,
        // so the discipline alone doesn't prove that there is a limit.
        let missing = interfaces.filter {
            !limited.contains($0) || missingRateLimits[$0] != nil || gatewayPorts[$0] != unlimitedGatewayPorts[$0]
        }
        for interface in missing.sorted() {
            let port = gatewayPorts[interface]
            await apply(
                IngressRateLimit(
                    device: interface, ratePPS: linkLocalServiceRatePPS, unlimitedTCPPort: port,
                    startingOver: port != nil || unlimitedGatewayPorts[interface] != nil, tcBinaryPath: tcBinaryPath),
                to: interface)
            unlimitedGatewayPorts[interface] = missingRateLimits[interface] == nil ? port : nil
        }
    }

    /// Set a service port's rate limit, or log that the port goes without one.
    ///
    /// Open vSwitch can delete the discipline between the two commands, while it
    /// is still catching up with the port's setup, so a failure is tried again
    /// from the start. A host whose `tc` or kernel is too old for the limit
    /// fails every time, so a limit already known to be missing gets one try
    /// and no second warning.
    func apply(_ limit: IngressRateLimit?, to interface: String) async {
        guard let limit else { return }
        let isKnownMissing = missingRateLimits[interface] != nil
        let attempts = isKnownMissing ? 1 : Self.rateLimitAttempts
        for attempt in 1...attempts {
            do {
                for command in limit.commands { try await runNetnsCommand(command) }
                missingRateLimits[interface] = nil
                return
            } catch {
                guard attempt < attempts else {
                    missingRateLimits[interface] = limit
                    logger.log(
                        level: isKnownMissing ? .debug : .warning,
                        "Could not limit how fast guests may send to a service port; it works without a limit",
                        metadata: [
                            "interface": .string(interface),
                            "error": .string(error.localizedDescription),
                        ])
                    return
                }
                try? await Task.sleep(for: Self.rateLimitRetryDelay)
            }
        }
    }

    func observedResolverHostPorts(_ ovsManager: OVSManager, ipBinaryPath: String) async throws
        -> [ObservedResolverHostPort]
    {
        var found: [ObservedResolverHostPort] = []
        var network: ResolverHostNetwork?
        for interface in try await ovsManager.getInterfaces() {
            guard let ids = interface.external_ids,
                ids[ChassisServicePlan.managedKey] == ChassisServicePlan.managedValue,
                ids[ChassisServicePlan.roleKey] == ResolverHostPortPlan.roleValue,
                let raw = ids[ChassisServicePlan.networkIDKey],
                let networkId = UUID(uuidString: raw)
            else { continue }
            let addresses = ResolverHostPortPlan.parseAddresses(ids[ResolverHostPortPlan.addressesKey])
            let host: ResolverHostNetwork
            if let network {
                host = network
            } else {
                host = try await observeResolverHostNetwork(ipBinaryPath: ipBinaryPath)
                network = host
            }
            found.append(
                ObservedResolverHostPort(
                    networkId: networkId,
                    interfaceName: interface.name,
                    addresses: addresses,
                    isIntact: host.isIntact(interface.name, networkId: networkId, addresses: addresses)))
        }
        return found
    }

    private func observeResolverHostNetwork(ipBinaryPath: String) async throws -> ResolverHostNetwork {
        let ipv6 = ResolverSupervisionPolicy.supportsIPv6()
        return try ResolverHostNetwork(
            addressJSON: await run(ipBinaryPath, ResolverHostNetwork.addressQuery),
            ruleJSON: await run(ipBinaryPath, ResolverHostNetwork.ruleQuery(ipv6: false)),
            ruleJSON6: ipv6 ? await run(ipBinaryPath, ResolverHostNetwork.ruleQuery(ipv6: true)) : nil,
            routeJSON: await run(ipBinaryPath, ResolverHostNetwork.routeQuery(ipv6: false)),
            routeJSON6: ipv6 ? await run(ipBinaryPath, ResolverHostNetwork.routeQuery(ipv6: true)) : nil)
    }

    /// Returns the interface it built, or nil when it failed.
    func attemptResolverHostPortSetup(
        networkId: UUID, addresses: [String], ipBinaryPath: String, sysctlBinaryPath: String
    ) async -> String? {
        // A missing `tc` costs the policer, not the resolver: an unlimited but
        // working resolver beats no resolver, and the host preflight already
        // reports the tool as absent.
        let plan = ResolverHostPortPlan.plan(
            networkId: networkId, addresses: addresses, ipBinaryPath: ipBinaryPath,
            sysctlBinaryPath: sysctlBinaryPath,
            tcBinaryPath: tcBinaryPath ?? "tc",
            bridge: Self.ovnIntegrationBridge, ovsTimeoutSeconds: Self.ovsCommandTimeoutSeconds,
            ratePPS: tcBinaryPath == nil ? 0 : linkLocalServiceRatePPS)
        do {
            try await run("ovs-vsctl", plan.ovsAttach)
            _ = try await verifyOVSBinding(
                verify: plan.ovsVerify, device: plan.interfaceName, portName: plan.logicalPortName,
                stage: "attach")
            for command in plan.setup {
                try await runNetnsCommand(command)
            }
            await apply(plan.rateLimit, to: plan.interfaceName)
            unlimitedGatewayPorts[plan.interfaceName] = nil
            logger.info(
                "Realized resolver host port",
                metadata: [
                    "networkId": .string(networkId.uuidString),
                    "interface": .string(plan.interfaceName),
                    "addresses": .string(addresses.joined(separator: ",")),
                ])
            return plan.interfaceName
        } catch {
            logger.error(
                "Failed to realize resolver host port",
                metadata: [
                    "networkId": .string(networkId.uuidString),
                    "error": .string(error.localizedDescription),
                ])
            // Roll back so the next pass observes an honest "not built". A
            // half-built foot is worse here than elsewhere: CoreDNS binds these
            // addresses, so one that exists without its routing answers queries
            // whose replies go nowhere.
            await removeResolverHostPort(
                networkId: networkId, interfaceName: plan.interfaceName, addresses: addresses,
                ipBinaryPath: ipBinaryPath, quiet: true)
            return nil
        }
    }

    func removeResolverHostPort(
        networkId: UUID, interfaceName: String, addresses: [String], ipBinaryPath: String,
        quiet: Bool = false
    ) async {
        missingRateLimits[interfaceName] = nil
        unlimitedGatewayPorts[interfaceName] = nil
        let removal = ResolverHostPortPlan.teardownPlan(
            networkId: networkId, interfaceName: interfaceName, addresses: addresses,
            ipBinaryPath: ipBinaryPath, bridge: Self.ovnIntegrationBridge,
            ovsTimeoutSeconds: Self.ovsCommandTimeoutSeconds)
        // Rules first: they outlive the interface, which the OVS detach
        // destroys. Removing the device first would strand every rule that named
        // its address, and those accumulate in the host's policy table.
        for command in removal.commands {
            try? await runNetnsCommand(command)
        }
        do {
            try await run("ovs-vsctl", removal.ovsDetach)
        } catch {
            if !quiet {
                logger.warning(
                    "Failed to remove resolver host port",
                    metadata: [
                        "networkId": .string(networkId.uuidString),
                        "error": .string(error.localizedDescription),
                    ])
            }
            return
        }
        if !quiet {
            logger.info(
                "Removed resolver host port", metadata: ["networkId": .string(networkId.uuidString)])
        }
    }
    #endif

    func reconcileChassisServicePorts(_ desired: [UUID]?) async {
        #if os(Linux)
        guard let desired else { return }
        guard let ovsManager else { return }

        let observed: [ObservedChassisServicePort]
        do {
            observed = try await observedChassisServicePorts(ovsManager)
        } catch {
            // Without a trustworthy snapshot, removals can't be computed safely.
            // Creates are idempotent, so skip the whole pass and let the next
            // full desired-state payload retry rather than guess.
            logger.error(
                "Could not read chassis service ports; skipping this pass",
                metadata: ["error": .string(error.localizedDescription)])
            return
        }

        for port in observed {
            await apply(missingRateLimits[port.interfaceName], to: port.interfaceName)
        }
        for action in ChassisServiceReconciler.actions(desired: desired, observed: observed) {
            switch action {
            case .realize(let networkId):
                await attemptChassisServiceSetup(networkId: networkId)
            case .remove(let networkId, let interfaceName):
                await removeChassisServicePort(networkId: networkId, interfaceName: interfaceName)
            }
        }
        #endif
    }

    #if os(Linux)
    /// Every metadata interface this chassis currently owns, read from the
    /// interfaces' external-ids — never a name prefix, so an operator's own
    /// internal port on `br-int` is never a removal candidate.
    ///
    /// The namespace is probed alongside the row because the two have different
    /// lifetimes (see `ObservedChassisServicePort.namespacePresent`). A `stat` per
    /// network, no subprocess.
    func observedChassisServicePorts(_ ovsManager: OVSManager) async throws
        -> [ObservedChassisServicePort]
    {
        var found: [ObservedChassisServicePort] = []
        for interface in try await ovsManager.getInterfaces() {
            guard let ids = interface.external_ids,
                ids[ChassisServicePlan.managedKey] == ChassisServicePlan.managedValue,
                ids[ChassisServicePlan.roleKey] == ChassisServicePlan.roleValue,
                let raw = ids[ChassisServicePlan.networkIDKey],
                let networkId = UUID(uuidString: raw)
            else { continue }
            found.append(
                ObservedChassisServicePort(
                    networkId: networkId,
                    interfaceName: interface.name,
                    namespacePresent: FileManager.default.fileExists(
                        atPath: ChassisServicePlan.netnsPath(networkId: networkId))))
        }
        return found
    }

    /// Realize one network's metadata namespace, logging and swallowing failure
    /// so one bad network can't stall the sync.
    ///
    /// The logical switch port this binds to may not exist yet: on a
    /// non-controller agent the site's network controller writes it, and the two
    /// syncs are independent. That needs no retry logic — `ovn-controller`
    /// simply leaves the port unbound until the row appears, and the next full
    /// desired-state payload re-verifies.
    func attemptChassisServiceSetup(networkId: UUID) async {
        guard let ipBinaryPath else {
            let message =
                "Link-local services need the iproute2 `ip` tool, which was not found on this host; "
                + "guests on this network will not reach the metadata or resolver addresses"
            logger.warning(
                "\(message)",
                metadata: [
                    "networkId": .string(networkId.uuidString),
                    "searched": .string(SandboxJailerResolver.ipBinaryCandidates.joined(separator: ", ")),
                ])
            return
        }
        // A missing `tc` costs the policer, not the service: an unlimited but
        // working resolver beats no resolver, and the host preflight already
        // reports the tool as absent.
        let ratePPS = tcBinaryPath == nil ? 0 : linkLocalServiceRatePPS
        let plan = ChassisServicePlan.plan(
            networkId: networkId,
            ipBinaryPath: ipBinaryPath, tcBinaryPath: tcBinaryPath ?? "tc",
            bridge: Self.ovnIntegrationBridge, ovsTimeoutSeconds: Self.ovsCommandTimeoutSeconds,
            ratePPS: ratePPS)
        do {
            // Ordering is forced from both sides: the device cannot be moved
            // into a namespace that does not exist, and it cannot be moved
            // before the OVS attach creates it. Hence the attach between the two
            // halves of setup.
            for command in plan.namespaceSetup {
                try await runNetnsCommand(command)
            }
            try await run("ovs-vsctl", plan.ovsAttach)
            _ = try await verifyOVSBinding(
                verify: plan.ovsVerify, device: plan.interfaceName, portName: plan.logicalPortName,
                stage: "attach")
            for command in plan.interfaceSetup {
                try await runNetnsCommand(command)
            }
            await apply(plan.rateLimit, to: plan.interfaceName)
            // Re-read after the move. Moving a TAP out from under OVS silently
            // kills its port while the rows survive (STR-99); an internal port
            // is a different animal and should be fine, but "should be fine" is
            // exactly what that bug looked like, so prove it.
            let binding = try await verifyOVSBinding(
                verify: plan.ovsVerify, device: plan.interfaceName, portName: plan.logicalPortName,
                stage: "namespace-setup")
            logger.info(
                "Realized chassis service namespace",
                metadata: [
                    "networkId": .string(networkId.uuidString),
                    "netns": .string(plan.netnsName),
                    "interface": .string(plan.interfaceName),
                    "port": .string(plan.logicalPortName),
                    "ofport": .string(binding.ofport.map(String.init) ?? "unset"),
                ])
        } catch {
            logger.error(
                "Failed to realize chassis service namespace",
                metadata: [
                    "networkId": .string(networkId.uuidString),
                    "error": .string(error.localizedDescription),
                ])
            // Roll the namespace back so the next pass observes an honest
            // "not built" and rebuilds from scratch. Without this a setup that
            // died between `netns add` and the addresses would leave a namespace
            // that looks realized to every future observation while carrying no
            // addresses — the same silent half-built state the reboot case
            // produces, just reached a different way.
            await removeChassisServicePort(
                networkId: networkId, interfaceName: plan.interfaceName, quiet: true)
        }
    }

    /// Remove one network's metadata namespace and its OVS port. Each step is
    /// independently tolerant so a partial teardown still removes what it can.
    ///
    /// `interfaceName` is the device observed on the bridge rather than one
    /// rederived here, so teardown removes what it actually found.
    ///
    /// `quiet` marks the rollback path, where a failure is the *expected* shape
    /// (there may be nothing to remove yet) and the real error has already been
    /// logged by the caller.
    func removeChassisServicePort(
        networkId: UUID, interfaceName: String, quiet: Bool = false
    ) async {
        missingRateLimits[interfaceName] = nil
        // Like sandbox teardown, cleanup falls back to the PATH-resolved name:
        // it must attempt something on a host whose iproute2 was never resolved,
        // rather than refuse and leak a namespace forever.
        let removal = ChassisServicePlan.teardownPlan(
            networkId: networkId, interfaceName: interfaceName, ipBinaryPath: ipBinaryPath ?? "ip",
            bridge: Self.ovnIntegrationBridge, ovsTimeoutSeconds: Self.ovsCommandTimeoutSeconds)
        var failures = 0
        do {
            try await run("ovs-vsctl", removal.ovsDetach)
        } catch {
            failures += 1
            if !quiet {
                logger.warning(
                    "Failed to remove chassis service OVS port",
                    metadata: [
                        "networkId": .string(networkId.uuidString),
                        "interface": .string(interfaceName),
                        "error": .string(error.localizedDescription),
                    ])
            }
        }
        for command in removal.commands {
            do {
                try await runNetnsCommand(command)
            } catch {
                failures += 1
                if !quiet {
                    logger.warning(
                        "Failed to remove metadata namespace",
                        metadata: [
                            "networkId": .string(networkId.uuidString),
                            "command": .string(command.arguments.joined(separator: " ")),
                            "error": .string(error.localizedDescription),
                        ])
                }
            }
        }
        // Only claim what actually happened: a partial teardown leaves state
        // behind, and logging success over it is how a leak stays invisible.
        guard failures == 0, !quiet else { return }
        logger.info(
            "Removed chassis service namespace",
            metadata: [
                "networkId": .string(networkId.uuidString), "interface": .string(interfaceName),
            ])
    }
    #endif

    /// Converges the DHCP rows of every network. Those with DHCP off go last and
    /// share a new read: nothing else tells a row that a VM's start added since
    /// the pass read the table from one that doesn't exist.
    func convergeDHCP(for networks: [DesiredNetworkState]) async -> [ReconcileStepFailure] {
        var failures: [ReconcileStepFailure] = []
        for dhcpEnabled in [true, false] {
            #if os(Linux)
            if !dhcpEnabled { forgetPassRead(\.dhcpOptions) }
            #endif
            for network in networks where network.dhcpEnabled == dhcpEnabled {
                if let failure = await attemptDHCPConvergence(for: network, dhcpEnabled: dhcpEnabled) {
                    failures.append(
                        ReconcileStepFailure(
                            message: failure.message,
                            classification: failure.classification,
                            affectedNetworkIds: [validatedProtocolUUID(network.networkID)]))
                }
            }
        }
        return failures
    }

    /// Best-effort per-network DHCP row convergence; a failing network is
    /// logged and left for the next full desired-state payload, like other
    /// reconcile steps.
    func attemptDHCPConvergence(
        for network: DesiredNetworkState, dhcpEnabled: Bool
    ) async -> ReconcileStepFailure? {
        #if os(Linux)
        do {
            if !dhcpEnabled {
                try await removeDHCPOptions(
                    networkId: validatedProtocolUUID(network.networkID), networkName: network.name)
                return nil
            }
            if network.hasGateway, let cidr = IPv4CIDR(network.subnet) {
                // Masked, so the row key matches what the NIC path derives
                // from ip+netmask (the stored subnet may carry host bits).
                _ = try await ensureDHCPOptions(
                    networkId: validatedProtocolUUID(network.networkID),
                    networkName: network.name,
                    subnet: "\(cidr.networkAddress)/\(cidr.prefix)",
                    gateway: network.gateway,
                    dnsServers: network.dnsServers.values, domainName: network.optionalDomainName,
                    leaseTime: network.optionalLeaseTime.map(Int.init),
                    // `== true`, matching how the topology plan reads these
                    // fields: a control plane with no opinion advertises no
                    // route rather than one to an address it never asked to
                    // have published — and, for the resolver, leaves the guest
                    // pointed at the configured servers rather than at an
                    // address that may terminate nothing.
                    metadataEnabled: network.metadataEnabled,
                    resolverAddresses: network.resolverEnabled == true
                        ? network.resolverAddresses.values : [])
            }
            if network.hasSubnet6 {
                _ = try await ensureDHCPOptions6(
                    networkId: validatedProtocolUUID(network.networkID), networkName: network.name,
                    subnet6: network.subnet6,
                    dnsServers: network.dnsServers.values, domainName: network.optionalDomainName,
                    resolverAddresses: network.resolverEnabled == true
                        ? network.resolverAddresses.values : [])
            }
        } catch {
            logger.error(
                "DHCP options convergence failed for network",
                metadata: [
                    "network": .string(network.name),
                    "networkId": .string(network.networkID),
                    "error": .string(error.localizedDescription),
                ])
            return ReconcileStepFailure(
                message: "DHCP options for \(network.name): \(error.localizedDescription)",
                classification: (error as? any ClassifiableError)?.failureClassification ?? .transient)
        }
        #endif
        return nil
    }
}

extension NetworkServiceLinux {
    /// Announcing a network is part of its state, so an old sync must not turn it
    /// on or off (STR-448). Only the network controller gets the networks, and
    /// only its word decides what OVN announces.
    func acceptedUplink(
        _ site: DesiredSiteUplink?, networks: [DesiredNetworkState], authoritative: Bool
    ) async -> DesiredSiteUplink? {
        guard authoritative else { return site }
        let stale = networks.filter { network in
            let accepted = networkGenerationLedger.acceptedGeneration(for: validatedProtocolUUID(network.networkID))
            return accepted.map { $0 > network.generation } ?? false
        }
        // Prepare and place can have identical translator policy. A delayed
        // prepare must not restore the old gateway order on the controller.
        if usesTranslationBridge, stale.contains(where: { $0.externalAccess }),
            site?.gatewayChassisNames != siteUplink?.gatewayChassisNames
        {
            return siteUplink
        }
        if !stale.isEmpty, site?.optionalTranslation != siteUplink?.optionalTranslation {
            return siteUplink
        }
        return AnnouncedNetwork.keeping(
            Set(stale.map { validatedProtocolUUID($0.networkID) }), from: siteUplink, in: site)
    }

    /// The authoritative half of a network pass: topology, load balancers,
    /// DHCP options, DNS zones, security groups and network ACLs. Everything
    /// here writes the site's shared topology, which is why the caller runs it
    /// inside the controller's write fence; per-host work stays outside.
    private func reconcileAuthoritativeTopology(
        current: [DesiredNetworkState], stale: [DesiredNetworkState],
        securityGroups: [DesiredSecurityGroup]?, dnsZones: [DesiredDNSZone]?
    ) async -> AuthoritativeTopologyPass {
        // Generation guard: apply only entries at least as new as what we last
        // applied for each network, so a reordered stale sync can't re-address
        // ports or re-add/remove SNAT with an outdated spec. A network skipped as
        // stale is still present, so its live objects are protected from teardown
        // (left exactly as-is); current networks are governed by the plan, so
        // their dropped objects — e.g. SNAT after externalAccess is turned off —
        // are still torn down. Only networks absent from the sync are torn down.
        var protected = NetworkReconciler.protectedTopology(forStale: stale)
        // Resolver service capability is still optional; protect an existing
        // resolver port when the control plane expresses no opinion about it.
        protected.formUnion(NetworkReconciler.serviceLocalPortProtection(for: current))

        var networkFailures: [ReconcileStepFailure] = []
        do {
            networkFailures += try await NetworkReconciler.reconcile(
                networks: current, actuator: self, logger: logger, protected: protected,
                announced: Set(AnnouncedNetwork.list(from: siteUplink).map(\.networkID)),
                usesTranslationBridge: usesTranslationBridge)
        } catch {
            // observeTopology failed (can't compute teardown safely); the
            // periodic level-triggered sync retries. Ensures already applied.
            logger.error(
                "Network reconciliation could not complete",
                metadata: ["error": .string(error.localizedDescription)])
            networkFailures.append(
                ReconcileStepFailure(
                    message: error.localizedDescription,
                    classification: (error as? any ClassifiableError)?.failureClassification ?? .transient))
        }
        let topologyFailures = networkFailures

        #if os(Linux)
        // Now that each router has its own address, and before the advertisers, so
        // that this pass already announces what moved.
        await moveRoutersAtRoutedSite(current, protected: protected, failures: topologyFailures)
        do {
            try await reconcileGatewayWatch()
        } catch {
            logger.error(
                "Could not set up the failover between the site's two gateway hosts",
                metadata: ["error": .string(error.localizedDescription)])
            networkFailures.append(
                ReconcileStepFailure(
                    message: "Failover between the gateway hosts: \(error.localizedDescription)",
                    classification: (error as? any ClassifiableError)?.failureClassification ?? .transient,
                    affectedNetworkIds: Set(
                        current.filter(\.externalAccess).map { validatedProtocolUUID($0.networkID) })))
        }
        do {
            try await reconcileAdvertiserRouters(
                site: siteUplink, chassis: siteUplink?.hosts.values.compactMap(\.optionalChassisName) ?? [])
        } catch {
            logger.error(
                "Could not set up what the site's hosts announce",
                metadata: ["error": .string(error.localizedDescription)])
            networkFailures.append(
                ReconcileStepFailure(
                    message: "Announcing the site's addresses: \(error.localizedDescription)",
                    classification: (error as? any ClassifiableError)?.failureClassification ?? .transient,
                    affectedNetworkIds: Set(
                        current.filter(\.externalAccess).map { validatedProtocolUUID($0.networkID) })))
        }

        let loadBalancerOutcome = await LoadBalancerReconciler.reconcileWithOutcome(
            networks: current,
            actuator: self,
            logger: logger,
            protectedNetworkIDs: Set(stale.map { validatedProtocolUUID($0.networkID) }))
        lastObservedLoadBalancers = loadBalancerOutcome.observations
        networkFailures.append(contentsOf: loadBalancerOutcome.networkFailures)
        startBackendWatch()
        #else
        lastObservedLoadBalancers = nil
        #endif

        // Converge each network's DHCP_Options rows here, level-triggered,
        // not only when a NIC is realized: converged VMs never re-run
        // createVMNetwork, so this is the path that reaches a live network
        // whose DHCP config changed — including deleting its rows when DHCP is
        // turned off (their weak refs clear every port's binding).
        networkFailures.append(contentsOf: await convergeDHCP(for: current))

        // DNS zones (STR-39), converged here for the DHCP rows' reason and on
        // the same terms: records change when a VM anywhere in the site is
        // created, renamed, or deleted, none of which bumps this network's
        // generation, so the level-triggered network reconcile is the only path
        // that reaches them. After the topology pass, because a zone attaches
        // to switches that pass is what creates. Nil means the control plane
        // has no DNS opinion — leave every managed row alone, exactly like a
        // nil `dhcpEnabled`.
        if let dnsZones {
            do {
                let failures = try await DNSZoneReconciler.reconcile(
                    zones: dnsZones,
                    networkIDsBySwitchName: Dictionary(
                        current.map {
                            (
                                OVNNaming.switchName(networkId: validatedProtocolUUID($0.networkID)),
                                validatedProtocolUUID($0.networkID)
                            )
                        }, uniquingKeysWith: { first, _ in first }),
                    actuator: self,
                    logger: logger)
                networkFailures.append(contentsOf: failures)
            } catch {
                // The row snapshot couldn't be read, so teardown can't be
                // computed safely; the next full desired-state payload retries.
                logger.error(
                    "DNS zone reconciliation could not complete",
                    metadata: ["error": .string(error.localizedDescription)])
                networkFailures.append(
                    ReconcileStepFailure(
                        message: "DNS zone reconciliation: \(error.localizedDescription)",
                        classification: (error as? any ClassifiableError)?.failureClassification
                            ?? .transient))
            }
        }

        // Security groups (authority side): converge port groups + ACLs, then
        // this host's own ports' membership. Nil means the control plane has
        // no security-group opinion (predates the feature, or omits the field
        // for this pre-v20-registered agent — impossible here, but the
        // contract stands): touch nothing, exactly like the `networks` list's
        // absence semantics.
        var securityGroupTiersReady = false
        var observedSecurityGroups: [ObservedSecurityGroupState]?
        if let securityGroups {
            do {
                let result = try await SecurityGroupReconciler.reconcile(
                    securityGroups: securityGroups, actuator: self, logger: logger)
                securityGroupTiersReady = result.networkACLTierReady
                observedSecurityGroups = result.observations.map { observation in
                    if observation.status == .active {
                        securityGroupGenerations[validatedProtocolUUID(observation.id)] = observation.observedGeneration
                    }
                    return observation
                }
            } catch {
                logger.error(
                    "Security-group reconciliation could not complete",
                    metadata: ["error": .string(error.localizedDescription)])
                observedSecurityGroups = securityGroups.map {
                    failedSecurityGroupObservation($0, error: error)
                }
            }
        }

        // Network ACLs (authority side) run only after every managed security-
        // group port group has migrated to tier 2. An old tier-0
        // `allow-related` ACL is terminal and would bypass the tier-1 NACL.
        // Per-network nil remains no opinion; an explicit [] tears the policy
        // down. Stale networks are protected from the global observed-minus-
        // desired reap just like their topology is above.
        if current.contains(where: { $0.hasNetworkAcLs }) {
            if securityGroupTiersReady {
                do {
                    let failures = try await NetworkACLReconciler.reconcile(
                        networks: current,
                        protectedSwitchNames: Set(
                            stale.map { OVNNaming.switchName(networkId: validatedProtocolUUID($0.networkID)) }),
                        actuator: self,
                        logger: logger)
                    networkFailures.append(contentsOf: failures)
                } catch {
                    logger.error(
                        "Network ACL reconciliation could not complete",
                        metadata: ["error": .string(error.localizedDescription)])
                    networkFailures.append(
                        ReconcileStepFailure(
                            message: "Network ACL reconciliation: \(error.localizedDescription)",
                            classification: (error as? any ClassifiableError)?.failureClassification
                                ?? .transient))
                }
            } else {
                logger.warning(
                    "Network ACL reconciliation deferred until every managed security group uses the tiered ACL schema")
                networkFailures.append(
                    ReconcileStepFailure(
                        message:
                            "Network ACL reconciliation is blocked until every security group uses the tiered ACL schema",
                        classification: .blocked))
            }
        }

        var uplinkSwitches: [String: ObservedUplinkSwitch] = [:]
        #if os(Linux)
        await restoreRouterAdvertisements()
        // Last, because checking a router that moved can take a while.
        await moveRoutersToUplinkSwitch(current, protected: protected, failures: topologyFailures)
        uplinkSwitches = await observeUplinkSwitches(current)
        #endif
        return AuthoritativeTopologyPass(
            networkFailures: networkFailures, observedSecurityGroups: observedSecurityGroups,
            uplinkSwitches: uplinkSwitches)
    }

    private func failedSecurityGroupObservation(
        _ group: DesiredSecurityGroup,
        failure: ReconcileStepFailure
    ) -> ObservedSecurityGroupState {
        ObservedSecurityGroupState(
            id: validatedProtocolUUID(group.id),
            observedGeneration: securityGroupGenerations[validatedProtocolUUID(group.id)] ?? 0,
            status: .error,
            lastError: failure.message,
            failedGeneration: group.generation,
            failureClassification: observedClassification(failure.classification))
    }
}

/// What the authoritative half of a network pass produced.
struct AuthoritativeTopologyPass {
    var networkFailures: [ReconcileStepFailure]
    var observedSecurityGroups: [ObservedSecurityGroupState]?
    /// By router key, for routers with their own uplink address.
    var uplinkSwitches: [String: ObservedUplinkSwitch] = [:]
}
