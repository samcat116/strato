import Foundation
import Logging
import StratoShared
import StratoAgentCore

#if os(Linux)
import SwiftOVN
#endif

/// Connects this host to its site's outside network, and puts it back as it was
/// when nothing asks for that anymore. `HostUplinkPlan` decides what to change.
///
/// This runs on every host, not only on the network controller's: OVN handles a
/// floating IP on the host that runs the VM, so that host needs a bridge to the
/// outside of its own.
extension NetworkServiceLinux {
    /// `async`, or the default in the protocol's extension would win over it.
    func hostUplinkHealth() async -> HostUplinkStatus {
        guard let status = hostUplinkStatus else { return .notNeeded }
        #if os(Linux)
        // Read each time: a cable can come loose between two syncs. If it can't
        // be read, the result of the last sync stands.
        if status == .ready, let bridge = hostUplinkBridge,
            let problem = try? await observeBridges().first(where: { $0.name == bridge })?.linkProblem
        {
            return .failed(problem)
        }
        if status == .ready, await isCutOffFromUpstream() {
            return .failed("This host has no BGP session with an upstream router")
        }
        #endif
        return status
    }

    /// At a BGP site a host without a session has no way out and nobody knows the
    /// way to it, whatever its links and tunnels do (STR-446). Also arms the gateway watch's
    /// delay before it takes over again.
    func isCutOffFromUpstream() async -> Bool {
        guard siteUplink?.uplinkType == .bgp else { return false }
        let settings = siteUplink
        guard await hasUpstreamSession() == false, settings == siteUplink else { return false }
        // The heartbeat may see the reset before BFD drops.
        upstreamRecovery = .isolated
        return true
    }

    func uplinkReady() async -> Bool? {
        guard hostUplinkStatus != nil else { return nil }
        let isReady = await hostUplinkHealth() == .ready
        guard isReady else {
            hostUplinkFailedAt = .now
            return false
        }
        // A link that goes up and down must not move the gateways each time.
        if let failedAt = hostUplinkFailedAt, ContinuousClock.now - failedAt < Self.uplinkSettlingTime { return false }
        hostUplinkFailedAt = nil
        return true
    }

    private static let uplinkSettlingTime = Duration.seconds(60)

    #if os(Linux)
    func reconcileHostUplink() async {
        let status: HostUplinkStatus
        do {
            // While an operator moves the host's card, the bridge is not ours.
            guard let lock = try hostUplinkMoves.lock() else { return }
            defer { withExtendedLifetime(lock) {} }
            if let move = try hostUplinkMoves.load(), move.isUnresolved {
                guard move.phase == .undoFailed else { return }
                throw NetworkError.invalidConfiguration(
                    "moving \(move.card) to \(move.bridge) ended halfway. \(move.problem ?? "")")
            }
            status = try await convergeHostUplink()
        } catch {
            status = .failed("Could not set up this host's uplink: \(error.localizedDescription)")
        }
        if status != hostUplinkStatus {
            if case .failed(let reason) = status {
                logger.error("This host has no working uplink", metadata: ["reason": .string(reason)])
            } else {
                logger.info("Host uplink changed", metadata: ["status": .string("\(status)")])
            }
        }
        hostUplinkStatus = status
    }

    /// FRR is set up first in a sync, so this can't wait for `convergeHostUplink`.
    func refusedAnnouncements(at site: DesiredSiteUplink?) async -> Set<UUID> {
        let announced = AnnouncedNetwork.list(from: site)
        guard !announced.isEmpty else { return [] }
        do {
            let host = try await observeRouting(guestDevices: [])
            return Set(announced.filter { $0.conflict(with: host) != nil }.map(\.networkID))
        } catch {
            logger.warning(
                "Can't read this host's routes to compare them with the networks to announce",
                metadata: ["error": .string(error.localizedDescription)])
            return Set(refusedAnnouncements.keys)
        }
    }

    private func convergeHostUplink() async throws -> HostUplinkStatus {
        let target = try HostUplinkTarget(
            site: siteUplink, configured: uplinkConfig, host: hostUplink, chassis: chassisConfig)
        let state = try await observeHostUplink(target: target)
        let markers = NAT64.forwardingDirectory
        var translatorForwarding = Set<String>()
        if target?.routed != nil, Self.ownsTranslatorUnit {
            do {
                translatorForwarding = Set(try FileManager.default.contentsOfDirectory(atPath: markers))
            } catch CocoaError.fileReadNoSuchFile {
                // No running translator.
            }
        }
        let plan = HostUplinkPlan(
            target: target, state: state, translatorForwarding: translatorForwarding, read: Self.readKernelSetting)
        if plan.refused != refusedAnnouncements {
            for (network, reason) in plan.refused where refusedAnnouncements[network] != reason {
                logger.warning(
                    "This host can't announce a network's private subnet or reach it",
                    metadata: ["networkId": .string(network.uuidString), "reason": .string(reason)])
            }
            refusedAnnouncements = plan.refused
        }
        if let routed = plan.routed, let bridge = plan.bridge {
            // First, because every step after it opens a way from VMs to this host.
            try await uplinkFirewall.install(
                UplinkFirewallRules(bridge: bridge, uplink: routed, links: plan.uplinkDevices).script)
        }
        try await apply(plan.before)
        if !plan.commands.isEmpty {
            // Without --no-wait, so Open vSwitch has applied it when this returns.
            try await run("ovs-vsctl", ["--timeout=\(Self.ovsCommandTimeoutSeconds)"] + plan.ovsArguments)
            logger.info(
                "Changed this host's uplink", metadata: ["commands": .string(plan.ovsArguments.joined(separator: " "))])
        }
        // Commit ownership in OVS first. The unit's stop hook restores only
        // links whose marker still exists. A concurrent stop may have run already.
        for link in plan.adoptedForwarding {
            do {
                try FileManager.default.removeItem(atPath: markers + "/" + link)
            } catch CocoaError.fileNoSuchFile {
                // systemd already removed the runtime directory.
            }
            let key = "net/ipv4/conf/\(link)/forwarding"
            if Self.readKernelSetting(key) != "1" { try Self.writeKernelSetting(key, "1") }
        }
        hostUplinkBridge = plan.bridge
        hostUplinkLinks = plan.routed == nil ? [] : plan.uplinkDevices
        for card in plan.cardsUp { try await run("ip", ["link", "set", "dev", card, "up"]) }
        for card in plan.cardsDown { try await run("ip", ["link", "set", "dev", card, "down"]) }
        if let bridge = plan.bridge, plan.problem == nil || plan.routed != nil {
            // Bridges from older agents can lack it.
            try await ensureBridgeLocalPort(bridge)
        }
        try await apply(plan.after)
        if let routed = plan.routed, let bridge = plan.bridge, !plan.isEmpty {
            await announce(routed, on: bridge)
        }
        // A routed uplink that the plan didn't get to undo still needs its rules.
        if plan.routed == nil, !plan.leavesHostAlone { try await uplinkFirewall.remove() }
        if let problem = plan.problem { return .failed(problem) }
        if let routed = plan.routed, let bridge = plan.bridge,
            let problem = await firewallProblem(routed, bridge: bridge, links: plan.uplinkDevices)
        {
            return .failed(problem)
        }
        return target == nil ? .notNeeded : .ready
    }

    /// Not having done this costs up to two minutes (`uplinkSwitchRouterOptions`),
    /// so a failure doesn't fail the uplink.
    private func announce(_ routed: RoutedHostUplink, on bridge: String) async {
        do {
            for frame in routed.announcements {
                try await run(
                    "ovs-ofctl", ["packet-out", bridge, "in_port=LOCAL packet=\(frame) actions=NORMAL"])
            }
        } catch {
            logger.warning(
                "Can't announce the gateway's MAC address to the project routers",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    private func apply(_ steps: [HostNetworkStep]) async throws {
        guard !steps.isEmpty else { return }
        for step in steps {
            switch step {
            case .ip(let arguments): try await run("ip", arguments)
            case .set(let key, let value): try Self.writeKernelSetting(key, value)
            }
        }
        logger.info("Changed this host's routing", metadata: ["steps": .string("\(steps)")])
    }

    /// Nil when the device or the address family doesn't exist here.
    private static func readKernelSetting(_ key: String) -> String? {
        try? String(contentsOfFile: "/proc/sys/\(key)", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func writeKernelSetting(_ key: String, _ value: String) throws {
        // Not atomically: that would write another file next to it.
        guard let file = FileHandle(forWritingAtPath: "/proc/sys/\(key)") else {
            throw NetworkError.invalidConfiguration(
                "cannot set the kernel setting \(key) to \(value). The agent needs root, and in a container a "
                    + "writable /proc/sys")
        }
        defer { try? file.close() }
        try file.write(contentsOf: Data(value.utf8))
    }

    /// Nil as well when the rules can't be read. The uplink may work then.
    private func firewallProblem(_ routed: RoutedHostUplink, bridge: String, links: [String]) async -> String? {
        do {
            // The full ruleset of a host with many containers is large.
            let tables = try ForwardFirewall(json: [await run("nft", ["-j", "list", "chains"])]).forwardTables
            var json: [String] = []
            var listings: [String] = []
            for table in tables {
                let table = ["list", "table", table.family, table.name]
                json.append(try await run("nft", ["-j"] + table))
                if ForwardFirewall.needsListing(json: json[json.count - 1]) {
                    listings.append(try await run("nft", ["-a"] + table))
                }
            }
            canCheckFirewall = true
            return routed.firewallProblem(
                try ForwardFirewall(json: json, listings: listings), bridge: bridge, links: links)
        } catch {
            if canCheckFirewall {
                logger.warning(
                    "Can't check whether this host's firewall drops forwarded traffic",
                    metadata: ["error": .string(error.localizedDescription)])
            }
            canCheckFirewall = false
            return nil
        }
    }

    func observeBridges() async throws -> [HostUplinkState.Bridge] {
        guard let ovsManager else { throw NetworkError.notConnected("OVS manager not connected") }
        return try await observeBridges(interfaceRows: try await ovsManager.getInterfaces())
    }

    private func observeBridges(interfaceRows: [OVSInterface]) async throws -> [HostUplinkState.Bridge] {
        guard let ovsManager else { throw NetworkError.notConnected("OVS manager not connected") }
        let interfaces = Dictionary(
            interfaceRows.compactMap { row in
                row.uuid.map {
                    (
                        $0,
                        HostUplinkState.Interface(
                            name: row.name, type: row.interfaceType ?? "", error: row.error,
                            isLinkUp: row.link_state.map { $0 == "up" })
                    )
                }
            }, uniquingKeysWith: { first, _ in first })
        let ports = Dictionary(
            try await ovsManager.getPorts().compactMap { row in
                row.uuid.map {
                    (
                        $0,
                        HostUplinkState.Port(
                            name: row.name, externalIDs: row.external_ids ?? [:],
                            interfaces: row.interfaces.compactMap { interfaces[$0] })
                    )
                }
            }, uniquingKeysWith: { first, _ in first })
        return try await ovsManager.getBridges().map { row in
            HostUplinkState.Bridge(
                name: row.name, externalIDs: row.external_ids ?? [:], otherConfig: row.other_config ?? [:],
                ports: (row.ports ?? []).compactMap { ports[$0] })
        }
    }

    private func observeHostUplink(target: HostUplinkTarget?) async throws -> HostUplinkState {
        guard let ovsManager else { throw NetworkError.notConnected("OVS manager not connected") }
        let record = try await run(
            "ovs-vsctl",
            ["--timeout=\(Self.ovsCommandTimeoutSeconds)", "get", "open_vswitch", ".", "external_ids"])
        let externalIDs = OVNChassisBootstrap.parseExternalIDs(record)
        let interfaceRows = try await ovsManager.getInterfaces()
        let bridges = try await observeBridges(interfaceRows: interfaceRows)

        // The configured card, and what the agent added before.
        var names = Set([target?.interface].compactMap { $0 })
        for bridge in bridges {
            if bridge.externalIDs[HostUplinkPlan.bridgeKey] != nil || target?.routed != nil {
                names.insert(bridge.name)
            }
            names.formUnion(bridge.ports.filter { $0.externalIDs[HostUplinkPlan.cardKey] != nil }.map(\.name))
        }
        var devices: [String: HostUplinkState.Device] = [:]
        for name in names { devices[name] = try await observeDevice(name) }
        var routing = HostRouting()
        if target?.routed != nil || bridges.contains(where: { $0.externalIDs[HostUplinkPlan.addressesKey] != nil })
            || externalIDs[HostUplinkPlan.sharedCardKey] != nil
        {
            let guestDevices = interfaceRows.filter {
                $0.external_ids?[ChassisServicePlan.roleKey] == ResolverHostPortPlan.roleValue
            }.map(\.name)
            routing = try await observeRouting(guestDevices: Set(guestDevices))
        }
        return HostUplinkState(externalIDs: externalIDs, bridges: bridges, devices: devices, routing: routing)
    }

    func hostAddresses() async -> [HostRouting.Address]? {
        do {
            let routing = try HostRouting(
                addressJSON: await run("ip", ["-j", "addr", "show"]), routeJSON: [], ruleJSON: "", devices: [],
                guestDevices: [])
            let bridge = hostUplinkBridge ?? hostUplink?.bridge ?? uplinkConfig?.bridge
            return routing.ownAddresses(bridge: bridge, site: siteUplink)
        } catch {
            logger.warning("Can't read this host's addresses", metadata: ["error": .string("\(error)")])
            return nil
        }
    }

    func hostNetworkUse() async -> HostNetworkUse? {
        do {
            let routing = try await observeRouting(guestDevices: [])
            let bridges = try await observeBridges().flatMap { bridge in
                bridge.ports.flatMap(\.interfaces).map { ($0.name, bridge.name) }
            }
            return HostNetworkUse(
                routing: routing, bridges: Dictionary(bridges, uniquingKeysWith: { first, _ in first }),
                uplinkDevices: Set(hostUplinkLinks.isEmpty ? [hostUplinkBridge].compactMap { $0 } : hostUplinkLinks),
                tunnelAddress: try? await overlayAddress())
        } catch {
            logger.warning("Can't read how this host uses its network", metadata: ["error": .string("\(error)")])
            return nil
        }
    }

    /// A fresh answer from the router on the peering LAN is required before
    /// this host takes another host's gateway. Failure to observe or probe it
    /// supplies no evidence that this host can take traffic.
    func peeredUpstreamAnswers(networkController: String) async -> Bool {
        guard let site = siteUplink, site.uplinkType == .peered,
            let configuredAddress = hostUplink?.peeredGatewayWitness
        else { return false }
        do {
            guard
                let witness = PeeredGatewayWitness(
                    site: site, networkController: networkController, host: try await observeRouting(guestDevices: []),
                    configuredAddress: configuredAddress)
            else { return false }
            return try await OVNUplinkPath.upstreamAnswers(witness)
        } catch {
            return false
        }
    }

    func observeRouting(guestDevices: Set<String>) async throws -> HostRouting {
        let devices = try FileManager.default.contentsOfDirectory(atPath: "/sys/class/net")
        let hasIPv6 = FileManager.default.fileExists(atPath: "/proc/sys/net/ipv6")
        return try HostRouting(
            addressJSON: await run("ip", ["-j", "addr", "show"]),
            routeJSON: [
                await run("ip", ["-j", "-4", "route", "show"]),
                hasIPv6 ? await run("ip", ["-j", "-6", "route", "show"]) : "",
            ],
            ruleJSON: hasIPv6 ? await run("ip", ["-j", "-6", "rule", "show"]) : "",
            devices: Set(devices), guestDevices: guestDevices)
    }

    /// Nil when the host has no such device.
    private func observeDevice(_ name: String) async throws -> HostUplinkState.Device? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/sys/class/net/\(name)") else {
            return nil
        }
        let users = entries.filter { $0.hasPrefix("upper_") }.map { String($0.dropFirst("upper_".count)) }
        return try HostUplinkState.Device(
            addressJSON: await run("ip", ["-j", "addr", "show", "dev", name]),
            routeJSON: [
                await run("ip", ["-j", "-4", "route", "show", "dev", name]),
                await run("ip", ["-j", "-6", "route", "show", "dev", name]),
            ],
            // Every device on an Open vSwitch bridge has this one.
            users: users.filter { $0 != "ovs-system" }.sorted())
    }
    #endif
}
