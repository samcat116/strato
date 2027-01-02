import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN
#endif

/// Failover at a site with two usable gateway hosts, which OVN can't do by itself
/// (STR-438, see `GatewayHostWatch`). Only the site's network controller does this:
/// the databases run on its host, so it can still write when the other one is gone.
extension NetworkServiceLinux {
    enum UpstreamRecovery: Equatable {
        case healthy
        case isolated
        case waiting(ContinuousClock.Instant)

        /// Only a known local outage arms the delay. Require another tunnel
        /// sample after two watch intervals if the peer never answers.
        mutating func withholdTakeover(session: Bool?, tunnelsUp: Bool, at now: ContinuousClock.Instant) -> Bool {
            guard let session else {
                // Preserve the normal FRR read-error policy outside known recovery.
                if case .healthy = self { return false }
                return true
            }
            guard session else {
                self = .isolated
                return true
            }
            if tunnelsUp { self = .healthy }
            switch self {
            case .healthy: return false
            case .isolated:
                self = .waiting(now)
                return true
            case .waiting(let start):
                guard now - start >= .seconds(2) else { return true }
                self = .healthy
                return false
            }
        }
    }

    static let gatewayProbeRoleValue = "gateway-probe"

    func stopGatewayWatch() {
        gatewayWatchTask?.cancel()
        gatewayWatchTask = nil
        gatewayWatch = GatewayHostWatch()
        upstreamRecovery = .healthy
        watchedGateways = [:]
        settledGatewayHosts = nil
        isPeeredGatewayTakeoverWithheld = false
        didWarnPeeredWitnessDisabled = false
    }

    #if os(Linux)
    /// A router that carries no traffic. It is bound to all the hosts to watch, and
    /// that makes OVN run BFD on the tunnels between them. With one row per
    /// project router it wouldn't.
    private static let gatewayProbe = (
        router: "lr-gateway-probe", port: "lrp-gateway-probe", mac: "02:05:00:00:00:01",
        // The schema wants an address. The port is on no switch, so nobody sees it.
        address: "169.254.255.1/32"
    )

    /// Runs after the project routers have their rows.
    func reconcileGatewayWatch() async throws {
        let hosts = siteUplink?.gatewayChassisNames
        let ports = Set(uplinkPortNames.values)
        watchedGateways = watchedGateways.filter { ports.contains($0.key) }
        guard GatewayChassisPlan.needsWatch(hosts), let hosts, !watchedGateways.isEmpty else {
            stopGatewayWatch()
            try await removeGatewayProbe()
            return
        }
        settledGatewayHosts = nil
        warnIfPeeredWitnessDisabled()
        let local = try await localChassisSystemID()
        try await ensureGatewayProbe(hosts: hosts.union([local]))
        guard gatewayWatchTask == nil else { return }
        // It decides from rows as they are now, not as the pass that starts it read them.
        gatewayWatchTask = NorthboundPassReads.$currentPass.withValue(nil) {
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.checkGateways(networkController: local)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func warnIfPeeredWitnessDisabled() {
        guard siteUplink?.uplinkType == .peered, hostUplink?.peeredGatewayWitness == nil,
            !didWarnPeeredWitnessDisabled
        else { return }
        didWarnPeeredWitnessDisabled = true
        logger.warning(
            "Peered gateway takeover has no independent witness; legacy tunnel-only failover remains enabled. Set [host_uplink] peered_gateway_witness on the peering LAN."
        )
    }

    func ensureGatewayProbe(hosts: Set<String>) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let probe = Self.gatewayProbe
        let externalIDs = [Self.managedKey: Self.managedValue, Self.externalRoleKey: Self.gatewayProbeRoleValue]
        let router = try await ovnManager.getLogicalRouter(named: probe.router)
        if router == nil {
            _ = try await ovnManager.createLogicalRouter(
                OVNLogicalRouter(name: probe.router, external_ids: externalIDs))
        }
        var port = try await ovnManager.getLogicalRouterPort(named: probe.port)
        if port?.uuid.map({ router?.ports?.contains($0) == true }) != true {
            if port != nil { try await removeRouterPort(name: probe.port) }
            _ = try await ovnManager.createLogicalRouterPort(
                OVNLogicalRouterPort(
                    name: probe.port, mac: probe.mac, networks: [probe.address], external_ids: externalIDs),
                onRouter: probe.router)
            port = try await ovnManager.getLogicalRouterPort(named: probe.port)
        }
        guard let port else { throw NetworkError.ovnError("router port \(probe.port) not found") }
        let targets = hosts.sorted().enumerated().map {
            GatewayChassisTarget(chassisName: $1, priority: hosts.count - $0, isFromSite: true)
        }
        try await apply(
            GatewayChassisPlan.steps(targets: targets, existing: try await gatewayChassisBindings(of: port)),
            toPort: probe.port)
    }

    private func removeGatewayProbe() async throws {
        guard let router = try await ovnManager?.getLogicalRouter(named: Self.gatewayProbe.router),
            Self.isManaged(router.external_ids)
        else { return }
        // Takes the port and its rows with it.
        try await removeRouter(name: router.name)
    }

    private func checkGateways(networkController: String) async {
        guard isConnected, topologyAuthority, let hosts = siteUplink?.gatewayChassisNames else { return }
        do {
            let output = try await run(
                "ovs-vsctl", ["--timeout=\(Self.ovsCommandTimeoutSeconds)"] + GatewayHostWatch.tunnelArguments)
            try await checkGateways(
                networkController: networkController,
                up: try GatewayHostWatch.hostsWithTunnel(among: hosts, output: output),
                inUse: { try await self.gatewaysInUse($0) })
        } catch {
            guard !Task.isCancelled else { return }
            logger.warning(
                "Could not check the site's gateway hosts; retrying",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    /// - Parameters:
    ///   - up: The hosts to which a tunnel works.
    ///   - peeredUpstream: A fresh, positive witness from the peering LAN, injected by tests.
    ///   - inUse: Which of these router ports still answer on the outside network.
    func checkGateways(
        networkController: String, up: Set<String>, at now: ContinuousClock.Instant = .now,
        peeredUpstream: (() async -> Bool)? = nil,
        inUse: ([OVNLogicalRouterPort]) async throws -> Set<String>
    ) async throws {
        let epoch = topologyEpoch
        let settings = siteUplink
        let watched = watchedGateways
        func stillCurrent() -> Bool {
            !Task.isCancelled && topologyAuthority && topologyEpoch == epoch && siteUplink == settings
                && watchedGateways == watched
        }
        let others = Set(watchedGateways.values.joined()).subtracting([networkController])
        gatewayWatch.observe(hosts: others, up: up, at: now)
        var hosts = Dictionary(uniqueKeysWithValues: others.map { ($0, gatewayWatch.reachability(of: $0, at: now)) })
        // Losing the tunnels to the other host can also mean that this one is cut
        // off, and then taking over would break what still works. Not asked while
        // all is well, because this runs every second.
        var isCutOff = false
        var withholding = false
        if settings?.uplinkType == .bgp {
            if hosts.values.contains(where: { $0 != .reachable }) || upstreamRecovery != .healthy {
                let session = await hasUpstreamSession()
                guard stillCurrent() else { return }
                isCutOff = session == false
                withholding = upstreamRecovery.withholdTakeover(
                    session: session, tunnelsUp: others.isSubset(of: up), at: now)
            }
        } else {
            upstreamRecovery = .healthy
        }
        hosts[networkController] = isCutOff ? .unreachable : (withholding ? .unknown : .reachable)
        guard stillCurrent(), hosts != settledGatewayHosts, let ovnManager else { return }

        // A partial write must be retried even if reachability returns to its previous value.
        settledGatewayHosts = nil
        let ports = try await ovnManager.getLogicalRouterPorts()
        let byName = Dictionary(ports.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = Dictionary(
            try await ovnManager.getGatewayChassis().compactMap { row in row.uuid.map { ($0, row.chassis_name) } },
            uniquingKeysWith: { first, _ in first })
        var moves: [(port: OVNLogicalRouterPort, from: String, to: String)] = []
        var repairs: [(name: String, key: String)] = []
        for port in ports {
            // With several rows, an operator has bound it to another host too.
            guard let order = watchedGateways[port.name], let refs = port.gateway_chassis, refs.count == 1,
                let current = rows[refs[0]]
            else { continue }
            var next = GatewayHostWatch.gateway(order: order, current: current) { hosts[$0] ?? .unknown }
            // The other host can look gone only because this one is cut off.
            if isCutOff, next == networkController { next = order.first { $0 != networkController } ?? next }
            if withholding, next == networkController { next = current }
            if next != current {
                moves.append((port, current, next))
            } else if usesTranslationBridge, let key = OVNNaming.routerKey(fromExternalRouterPortName: port.name),
                let peer = byName[NAT64.Port(key: key).name],
                (peer.gateway_chassis ?? []).compactMap({ rows[$0] }) != [current]
            {
                // The external move succeeded but its mirror may have failed on the last pass.
                repairs.append((port.name, key))
            }
        }
        // The BGP sessions of a peered site are between its hosts, not with
        // an independent router. Loss of the peer's tunnels proves neither
        // that the peer is dead nor that this controller can take its traffic.
        // If configured, keep the binding until the controller receives an
        // upstream answer. Without opt-in preserve existing site behavior.
        var withheldPeeredTakeover = false
        warnIfPeeredWitnessDisabled()
        if let site = siteUplink, site.uplinkType == .peered, hostUplink?.peeredGatewayWitness != nil,
            moves.contains(where: { $0.to == networkController && hosts[$0.from] == .unreachable })
        {
            let answers: Bool
            if let peeredUpstream {
                answers = await peeredUpstream()
            } else {
                answers = await peeredUpstreamAnswers(networkController: networkController)
            }
            guard siteUplink == site, topologyEpoch == epoch else { return }
            if !answers {
                moves.removeAll { $0.to == networkController && hosts[$0.from] == .unreachable }
                withheldPeeredTakeover = true
            }
        }
        if withheldPeeredTakeover, !isPeeredGatewayTakeoverWithheld {
            logger.warning(
                "Leaving the peered gateway on its current host: configured independent router is invalid, unreachable, or did not answer on the peering LAN",
                metadata: ["witness": .string(hostUplink?.peeredGatewayWitness?.description ?? "unknown")]
            )
        }
        isPeeredGatewayTakeoverWithheld = withheldPeeredTakeover
        let lost = moves.filter { hosts[$0.from] == .unreachable }
        let used = lost.isEmpty ? [] : try await inUse(lost.map(\.port))
        if !used.isEmpty, !isUnreachableGatewayInUse {
            logger.warning(
                "A gateway host doesn't answer to this one, but it still serves the outside network; leaving it",
                metadata: ["chassis": .string(Set(lost.map(\.from)).sorted().joined(separator: ", "))])
        }
        isUnreachableGatewayInUse = !used.isEmpty
        moves.removeAll { used.contains($0.port.name) }

        // Whether this is still the site's network controller is up to the database.
        guard stillCurrent() else { return }
        try await withTopologyFence(epoch) {
            for repair in repairs {
                // A sync or an operator may have changed the external binding since the snapshot.
                guard usesTranslationBridge, watchedGateways[repair.name] != nil,
                    let port = try await ovnManager.getLogicalRouterPort(named: repair.name)
                else { continue }
                let bindings = try await gatewayChassisBindings(of: port)
                guard stillCurrent(), bindings.count == 1, bindings[0].managed else { continue }
                try await mirrorGateway(key: repair.key, targets: [bindings[0].target])
            }
            for move in moves {
                // A sync or an operator may have changed it since.
                guard let port = try await ovnManager.getLogicalRouterPort(named: move.port.name) else { continue }
                let existing = try await gatewayChassisBindings(of: port)
                guard stillCurrent(), existing.count == 1, existing[0].managed,
                    existing[0].target.chassisName == move.from
                else {
                    continue
                }
                let target = GatewayChassisTarget(
                    chassisName: move.to, priority: GatewayChassisPlan.maxHosts, isFromSite: true)
                try await apply(
                    GatewayChassisPlan.steps(targets: [target], existing: existing), toPort: move.port.name)
                if usesTranslationBridge, let key = OVNNaming.routerKey(fromExternalRouterPortName: move.port.name) {
                    try await mirrorGateway(key: key, targets: [target])
                }
                logger.notice(
                    hosts[move.from] == .unreachable
                        ? "A gateway host stopped answering; moved its gateway to the other one"
                        : "Moved a gateway back to its first choice",
                    metadata: [
                        "port": .string(move.port.name), "from": .string(move.from), "to": .string(move.to),
                    ])
            }
        }
        guard stillCurrent() else { return }
        settledGatewayHosts = used.isEmpty && !withheldPeeredTakeover ? hosts : nil
    }

    /// Which routers another host still answers for.
    ///
    /// A host whose tunnels are cut can be fine otherwise. If this host took over
    /// too, both would use the same address and MAC address on one network. At a
    /// routed site there is no such network. There the question is whether this
    /// host is the one that is cut off (`isCutOffFromUpstream`).
    private func gatewaysInUse(_ ports: [OVNLogicalRouterPort]) async throws -> Set<String> {
        guard siteUplink?.uplinkType == .lan, let bridgeName = hostUplinkBridge,
            let bridge = try await observeBridges().first(where: { $0.name == bridgeName })
        else { return [] }
        let cards = bridge.cards.filter { $0.isLinkUp != false }.map(\.name)
        let probes = Self.gatewayProbes(for: ports, among: try await ovnManager?.getLogicalSwitchPorts() ?? [])
        var used: Set<String> = []
        for card in cards {
            for (vlan, targets) in probes {
                let answering = try await OVNUplinkPath.answering(Array(targets.keys), behind: card, vlan: vlan)
                used.formUnion(answering.flatMap { targets[$0] ?? [] })
            }
        }
        return used
    }

    /// What to ask for on each VLAN, and the router ports each answer stands for.
    /// Routers without an uplink address of their own share one.
    static func gatewayProbes(
        for ports: [OVNLogicalRouterPort], among switchPorts: [OVNLogicalSwitchPort]
    ) -> [UInt16?: [UplinkProbeTarget: Set<String>]] {
        let switchPorts = Dictionary(switchPorts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var probes: [UInt16?: [UplinkProbeTarget: Set<String>]] = [:]
        for port in ports {
            guard let address = port.networks.compactMap({ IPv4CIDR($0) }).first else { continue }
            // A router is on its own external switch or on the shared one. Its
            // own can be untagged while the shared one has a tag.
            let own = OVNNaming.routerKey(fromExternalRouterPortName: port.name)
                .flatMap { switchPorts[OVNNaming.localnetPortName(routerKey: $0)] }
            let localnet = own ?? switchPorts[OVNNaming.uplinkLocalnetPortName]
            let vlan = localnet?.tag.flatMap(UInt16.init(exactly:))
            let target = UplinkProbeTarget(address: "\(address.base)", mac: port.mac, isRouterPort: true)
            probes[vlan, default: [:]][target, default: []].insert(port.name)
        }
        return probes
    }
    #endif
}
