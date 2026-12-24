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
        #endif
        return status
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

    private func convergeHostUplink() async throws -> HostUplinkStatus {
        let target = try HostUplinkTarget(site: siteUplink, configured: uplinkConfig, host: hostUplink)
        let plan = HostUplinkPlan(target: target, state: try await observeHostUplink(card: target?.interface))
        if !plan.commands.isEmpty {
            // Without --no-wait, so Open vSwitch has applied it when this returns.
            try await run("ovs-vsctl", ["--timeout=\(Self.ovsCommandTimeoutSeconds)"] + plan.ovsArguments)
            logger.info(
                "Changed this host's uplink", metadata: ["commands": .string(plan.ovsArguments.joined(separator: " "))])
        }
        hostUplinkBridge = plan.bridge
        for card in plan.cardsUp { try await run("ip", ["link", "set", "dev", card, "up"]) }
        for card in plan.cardsDown { try await run("ip", ["link", "set", "dev", card, "down"]) }
        if let bridge = plan.bridge, plan.problem == nil {
            // Bridges from older agents can lack it.
            try await ensureBridgeLocalPort(bridge)
        }
        if let problem = plan.problem { return .failed(problem) }
        return target == nil ? .notNeeded : .ready
    }

    private func observeBridges() async throws -> [HostUplinkState.Bridge] {
        guard let ovsManager else { throw NetworkError.notConnected("OVS manager not connected") }
        let interfaces = Dictionary(
            try await ovsManager.getInterfaces().compactMap { row in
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
                name: row.name, externalIDs: row.external_ids ?? [:], ports: (row.ports ?? []).compactMap { ports[$0] })
        }
    }

    private func observeHostUplink(card: String?) async throws -> HostUplinkState {
        guard ovsManager != nil else { throw NetworkError.notConnected("OVS manager not connected") }
        let record = try await run(
            "ovs-vsctl",
            ["--timeout=\(Self.ovsCommandTimeoutSeconds)", "get", "open_vswitch", ".", "external_ids"])
        let bridges = try await observeBridges()

        // The configured card, and what the agent added before.
        var names = Set([card].compactMap { $0 })
        for bridge in bridges {
            if bridge.externalIDs[HostUplinkPlan.bridgeKey] != nil { names.insert(bridge.name) }
            names.formUnion(bridge.ports.filter { $0.externalIDs[HostUplinkPlan.cardKey] != nil }.map(\.name))
        }
        var devices: [String: HostUplinkState.Device] = [:]
        for name in names { devices[name] = try await observeDevice(name) }
        return HostUplinkState(
            externalIDs: OVNChassisBootstrap.parseExternalIDs(record), bridges: bridges, devices: devices)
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
