#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-438: the rows that bind a project router to its gateway hosts, against a
/// real `ovsdb-server`. Skipped without the packages that
/// `OVNTopologyHandoverFenceTests` needs.
@Suite(
    "OVN gateway hosts", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNGatewayHostsTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let router = DesiredRouter(
        name: "lr-a", routerKey: "a", ports: [], snatSubnets: ["10.1.0.0/24"], uplinkAddress: "203.0.113.17")

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private func withNorthbound(_ body: (RealNorthbound) async throws -> Void) async throws {
        let northbound = try RealNorthbound(group: group)
        do {
            try northbound.start()
            try await body(northbound)
        } catch {
            await northbound.shutDown()
            throw error
        }
        await northbound.shutDown()
    }

    /// Settings under which the chassis `ovn-<name>` of each host can be a gateway.
    private func site(_ names: String...) -> DesiredSiteUplink {
        let hosts = names.map { SiteUplinkHost(agentId: UUID(), name: $0, chassisName: "ovn-\($0)") }
        return DesiredSiteUplink(
            type: .lan, gatewayCIDR: "203.0.113.1/24", addressPools: [],
            gatewayHosts: hosts.map { SiteUplinkGatewayHost(agentId: UUID(uuidString: $0.agentID)!, name: $0.name) },
            // A host that isn't a gateway, and one whose name in OVN isn't known.
            hosts: hosts + [
                SiteUplinkHost(agentId: UUID(), name: "other", chassisName: "ovn-other"),
                SiteUplinkHost(agentId: UUID(), name: "new", chassisName: nil),
            ])
    }

    /// Chassis by falling priority, with the rows that belong to nothing.
    private func order(
        _ manager: OVNManager, of router: DesiredRouter? = nil
    ) async throws -> (chassis: [String], unreferenced: Int) {
        let name = (router ?? self.router).externalRouterPortName
        let port = try #require(await manager.getLogicalRouterPort(named: name))
        let rows = try await manager.getGatewayChassis()
        let bound = rows.filter { (port.gateway_chassis ?? []).contains($0.uuid ?? "") }
        return (
            bound.sorted { $0.priority > $1.priority }.map(\.chassis_name), rows.count - bound.count
        )
    }

    @Test("A router is bound to its gateway hosts, and the rows follow the site's hosts")
    func rowsFollowTheHosts() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            try await agent.ensureRouter(router)
            try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
            try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.17/24"])
            func bind(_ settings: DesiredSiteUplink?) async throws {
                await agent.setSiteUplink(settings)
                try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
            }

            // Without settings, only this host.
            try await bind(nil)
            #expect(try await order(manager) == (["ovn-nc"], 0))

            try await bind(site("nc", "b", "c"))
            let three = try await order(manager)
            #expect(Set(three.chassis) == ["ovn-b", "ovn-c", "ovn-nc"] && three.chassis.last == "ovn-nc")
            #expect(three.unreferenced == 0)
            let rows = Set(try await manager.getGatewayChassis().compactMap(\.uuid))
            try await bind(site("nc", "b", "c"))
            #expect(Set(try await manager.getGatewayChassis().compactMap(\.uuid)) == rows)

            // The first choice is drained, and then the last usable host.
            try await bind(site("nc", String(three.chassis[1].dropFirst("ovn-".count))))
            #expect(try await order(manager) == ([three.chassis[1], "ovn-nc"], 0))
            try await bind(site())
            #expect(try await order(manager) == ([three.chassis[1], "ovn-nc"], 0))

            try await bind(nil)
            #expect(try await order(manager) == (["ovn-nc"], 0))
        }
    }

    /// They share the MAC address as well, and the outside network would see it
    /// on two hosts.
    @Test("Routers that share an uplink address stay together on one host")
    func sharedAddressStaysTogether() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            await agent.setSiteUplink(site("b", "c", "d", "e", "f"))
            func orders(uplinkAddress: String?) async throws -> Set<[String]> {
                var orders: Set<[String]> = []
                for key in ["p", "q", "r", "s"] {
                    let router = DesiredRouter(
                        name: "lr-\(key)", routerKey: key, ports: [], snatSubnets: [], uplinkAddress: uplinkAddress)
                    try await agent.ensureRouter(router)
                    try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
                    try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.2/24"])
                    try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
                    orders.insert(try await order(manager, of: router).chassis)
                }
                return orders
            }
            #expect(try await orders(uplinkAddress: nil).count == 1)
            #expect(try await orders(uplinkAddress: "203.0.113.17").count > 1)
        }
    }

    @Test("The current gateway is what OVN reports, for the networks of that router")
    func currentGateway() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            try await agent.ensureRouter(router)
            try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
            try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.17/24"])
            let network = UUID()
            await agent.setUplinkPortNames([network: router.externalRouterPortName, UUID(): "lrp-ext-gone"])
            #expect(await agent.currentGateways().isEmpty)
            // `ovn-northd` writes this one.
            try northbound.transact(
                #"{"op":"update","table":"Logical_Router_Port","where":[["name","==","\#(router.externalRouterPortName)"]],"#
                    + #""row":{"status":["map",[["hosting-chassis","ovn-b"]]]}}"#)
            #expect(await agent.currentGateways() == [network: "ovn-b"])
        }
    }
}

extension NetworkServiceLinux {
    fileprivate func setSiteUplink(_ settings: DesiredSiteUplink?) { siteUplink = settings }
    fileprivate func setUplinkPortNames(_ names: [UUID: String]) { uplinkPortNames = names }
}
#endif
