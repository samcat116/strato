#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-412: making `ovn-northd` write the router advertisement options again.
/// The northbound database is a real `ovsdb-server`. What `ovn-northd` wrote to
/// the southbound one is given by the test, because only some versions lose the
/// options. Skipped without the packages that `OVNTopologyHandoverFenceTests` needs.
@Suite(
    "OVN router advertisements", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNRouterAdvertisementTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private static let sending = ["ipv6_ra_send_periodic": "true", "ipv6_ra_address_mode": "dhcpv6_stateful"]
    private static let silent = ["peer": "lsp"]

    /// A router with the ports `lrp-a` and `lrp-b`, which advertise, and `lrp-v4`,
    /// which doesn't. `lrp-operator` advertises too, but isn't Strato's.
    private func withRouter(_ body: (NetworkServiceLinux, OVNManager) async throws -> Void) async throws {
        let northbound = try RealNorthbound(group: group)
        do {
            try northbound.start()
            let manager = try await northbound.manager()
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "lr"))
            let managed = [NetworkServiceLinux.managedKey: NetworkServiceLinux.managedValue]
            for (index, port) in [
                ("lrp-a", NetworkReconciler.ipv6RAConfigs, managed),
                ("lrp-b", NetworkReconciler.ipv6RAConfigs, managed),
                ("lrp-v4", [:], managed), ("lrp-operator", NetworkReconciler.ipv6RAConfigs, [:]),
            ].enumerated() {
                _ = try await manager.createLogicalRouterPort(
                    OVNLogicalRouterPort(
                        name: port.0, mac: "02:00:00:00:00:0\(index)",
                        networks: ["10.\(index).0.1/24", "fd00:\(index)::1/64"], ipv6_ra_configs: port.1,
                        external_ids: port.2),
                    onRouter: "lr")
            }
            try await body(try await northbound.agent(), manager)
        } catch {
            await northbound.shutDown()
            throw error
        }
        await northbound.shutDown()
    }

    /// The refresh value of each port that has one.
    private func refreshed(_ manager: OVNManager) async throws -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: try await manager.getLogicalRouterPorts().compactMap { port in
                port.external_ids?[NetworkServiceLinux.advertisementRefreshKey].map { (port.name, $0) }
            })
    }

    @Test("Lost options change one port, with a new value each time and nothing else touched")
    func changesOnePort() async throws {
        try await withRouter { agent, manager in
            let before = try #require(await manager.getLogicalRouterPort(named: "lrp-a"))
            let lost = ["lrp-a": Self.silent, "lrp-b": Self.silent, "lrp-v4": Self.silent, "lrp-operator": Self.silent]

            try await agent.restoreRouterAdvertisements(
                of: agent.advertisingRouterPorts(), southboundOptions: lost)
            #expect(try await refreshed(manager) == ["lrp-a": "1"])
            try await agent.restoreRouterAdvertisements(
                of: agent.advertisingRouterPorts(), southboundOptions: lost)
            #expect(try await refreshed(manager) == ["lrp-a": "2"])

            let after = try #require(await manager.getLogicalRouterPort(named: "lrp-a"))
            #expect(after.uuid == before.uuid)
            #expect(after.mac == before.mac)
            #expect(Set(after.networks) == Set(before.networks))
            #expect(after.ipv6_ra_configs == before.ipv6_ra_configs)
            #expect(NetworkServiceLinux.isManaged(after.external_ids))
        }
    }

    @Test("A port that lost its options is found next to one that has them")
    func findsSecondPort() async throws {
        try await withRouter { agent, manager in
            try await agent.restoreRouterAdvertisements(
                of: agent.advertisingRouterPorts(),
                southboundOptions: ["lrp-a": Self.sending, "lrp-b": Self.silent])
            #expect(try await refreshed(manager) == ["lrp-b": "1"])
        }
    }

    @Test("Nothing changes while OVN advertises, or for ports it doesn't know yet or that aren't ours")
    func leavesOthersAlone() async throws {
        try await withRouter { agent, manager in
            try await agent.restoreRouterAdvertisements(
                of: agent.advertisingRouterPorts(),
                southboundOptions: ["lrp-a": Self.sending, "lrp-v4": Self.silent, "lrp-operator": Self.silent])
            #expect(try await refreshed(manager).isEmpty)
        }
    }
}
#endif
