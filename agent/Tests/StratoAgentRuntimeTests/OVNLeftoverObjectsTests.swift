#if os(Linux)
import Foundation
import Logging
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-387: rows that used to stay in the northbound database after a network
/// was deleted or `[ovn_uplink]` was taken out of the agent's configuration.
///
/// Run against a real `ovsdb-server`, because what is left behind depends on
/// what the schema collects by itself: a deleted switch takes its ports along,
/// while `DHCP_Options` rows and static routes outlive what they served. Needs
/// the same packages as `OVNTopologyHandoverFenceTests`; skipped without them.
@Suite(
    "OVN leftover objects", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNLeftoverObjectsTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private func network(
        _ id: UUID, key: String, octet: Int, externalAccess: Bool = false, generation: Int64 = 1
    ) -> DesiredNetworkState {
        DesiredNetworkState(
            networkId: id, name: key, subnet: "10.\(octet).0.0/24", gateway: "10.\(octet).0.1",
            routerKey: key, externalAccess: externalAccess, dhcpEnabled: true, generation: generation)
    }

    private func reconcile(
        _ networks: [DesiredNetworkState], on agent: NetworkServiceLinux
    ) async -> NetworkReconcileOutcome {
        await agent.reconcileNetworks(
            networks, authoritative: true, networkController: .init(epoch: 1),
            securityGroups: nil, portMemberships: [],
            metadataNetworks: nil, resolverNetworks: nil, dnsZones: nil, siteUplink: nil)
    }

    // MARK: - Host uplink

    @Test("The status of the host's uplink reaches callers through the service protocol")
    func hostUplinkStatus() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let service: any NetworkServiceProtocol = agent
            #expect(await service.hostUplinkHealth() == .notNeeded)
            // Unknown rather than broken, or every restart would move gateways.
            #expect(await service.uplinkReady() == nil)
            // No Open vSwitch here, so the host step has to fail.
            _ = await reconcile([], on: agent)
            guard case .failed = await service.hostUplinkHealth() else {
                Issue.record("a failed host step was not reported")
                return
            }
            #expect(await service.uplinkReady() == false)
        }
    }

    // MARK: - Deleted network

    @Test("Deleting a network removes its switch and DHCP rows and leaves its sibling's")
    func deletedNetworkLeavesNothing() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let (keptID, deletedID) = (UUID(), UUID())
            let kept = network(keptID, key: "kept", octet: 1)

            let created = await reconcile([kept, network(deletedID, key: "deleted", octet: 2)], on: agent)
            #expect(created.networks?.map(\.status) == [.active, .active])
            #expect(try await observer.getLogicalSwitches().count == 2)
            #expect(try await observer.getDHCPOptions().count == 2)

            let outcome = await reconcile([kept], on: agent)

            #expect(outcome.networks?.map(\.status) == [.active])
            #expect(try await observer.getLogicalSwitches().map(\.name) == [OVNNaming.switchName(networkId: keptID)])
            #expect(try await observer.getDHCPOptions().map(\.cidr) == ["10.1.0.0/24"])
            #expect(try await observer.getLogicalSwitchPorts().count == 1)
        }
    }

    /// The state hosts are in today: a switch stamped by an older agent, and
    /// DHCP rows whose switch somebody already removed by hand.
    @Test("Leftovers from an older agent are cleaned up, an operator's switches are not")
    func olderLeftoversAreCleanedUp() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            _ = try await observer.createLogicalSwitch(
                OVNLogicalSwitch(
                    name: OVNNaming.switchName(networkId: UUID()),
                    external_ids: ["subnet": "10.3.0.0/24", "description": "Auto-created network for VM"]))
            _ = try await observer.createDHCPOptions(
                OVNDHCPOptions(
                    cidr: "10.4.0.0/24", options: [:],
                    external_ids: DHCPRowIdentity.externalIDs(networkId: UUID(), networkName: "gone")))
            let operatorSwitch = OVNNaming.switchName(networkId: UUID())
            _ = try await observer.createLogicalSwitch(OVNLogicalSwitch(name: operatorSwitch))
            _ = try await observer.createDHCPOptions(OVNDHCPOptions(cidr: "10.5.0.0/24", options: [:]))

            _ = await reconcile([], on: agent)

            #expect(try await observer.getLogicalSwitches().map(\.name) == [operatorSwitch])
            #expect(try await observer.getDHCPOptions().map(\.cidr) == ["10.5.0.0/24"])
        }
    }

    /// An operator put an empty switch of their own where a deleted network's
    /// used to be, while that network's DHCP rows were still around.
    @Test("A leftover DHCP row does not take an operator's switch of the same name with it")
    func dhcpRowDoesNotClaimSwitch() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let id = UUID()
            let operatorSwitch = OVNNaming.switchName(networkId: id)
            _ = try await observer.createLogicalSwitch(
                OVNLogicalSwitch(name: operatorSwitch, external_ids: ["description": "mine"]))
            _ = try await observer.createDHCPOptions(
                OVNDHCPOptions(
                    cidr: "10.4.0.0/24", options: [:],
                    external_ids: DHCPRowIdentity.externalIDs(networkId: id, networkName: "gone")))

            _ = await reconcile([], on: agent)

            #expect(try await observer.getLogicalSwitches().map(\.name) == [operatorSwitch])
            #expect(try await observer.getDHCPOptions().isEmpty)
        }
    }

    @Test("A switch with a workload port is kept with its DHCP rows until the port is gone")
    func switchWaitsForWorkloadPorts() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let id = UUID()
            let switchName = OVNNaming.switchName(networkId: id)
            _ = await reconcile([network(id, key: "n", octet: 1)], on: agent)
            _ = try await observer.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "vm-port"), onSwitch: switchName)

            _ = await reconcile([], on: agent)
            #expect(try await observer.getLogicalSwitchPorts().map(\.name) == ["vm-port"])
            #expect(try await observer.getLogicalSwitches().map(\.name) == [switchName])
            #expect(try await observer.getDHCPOptions().count == 1)

            try await observer.deleteLogicalSwitchPort(named: "vm-port")
            _ = await reconcile([], on: agent)
            #expect(try await observer.getLogicalSwitches().isEmpty)
            #expect(try await observer.getDHCPOptions().isEmpty)
        }
    }

    // MARK: - Withdrawn uplink

    @Test("An agent without an uplink config removes the uplink an earlier config realized")
    func withdrawnUplinkLeavesNothing() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let web = network(UUID(), key: "p", octet: 1, externalAccess: true)
            _ = await reconcile([web], on: agent)
            try await seedUplink(on: observer, gatewayChassis: nil)

            let outcome = await reconcile([web], on: agent)

            #expect(try await observer.getLogicalSwitch(named: "ls-ext-p") == nil)
            #expect(try await observer.getLogicalSwitchPort(named: "ln-ext-p") == nil)
            #expect(try await observer.getLogicalSwitchPort(named: "lsp-ext-p-router") == nil)
            #expect(try await observer.getLogicalRouterPort(named: "lrp-ext-p") == nil)
            #expect(try await observer.getNATRules().isEmpty)
            // Only this agent's default route: the operator's own route stays.
            #expect(try await observer.getStaticRoutes().map(\.ip_prefix) == ["172.16.0.0/12"])
            // The tenant side is untouched, and the missing egress is still reported.
            #expect(try await observer.getLogicalRouter(named: "lr-p")?.ports?.count == 1)
            #expect(outcome.networks?.first?.failureClassification == .blocked)
        }
    }

    @Test("A stale network on the router keeps the whole uplink until it is current again")
    func staleNetworkKeepsUplink() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let (webID, dbID) = (UUID(), UUID())
            let web = network(webID, key: "p", octet: 1, externalAccess: true, generation: 2)
            let db = network(dbID, key: "p", octet: 2, externalAccess: true, generation: 2)
            _ = await reconcile([web, db], on: agent)
            try await seedUplink(on: observer, gatewayChassis: nil)

            let staleDB = network(dbID, key: "p", octet: 2, externalAccess: true, generation: 1)
            _ = await reconcile([web, staleDB], on: agent)
            #expect(try await observer.getLogicalSwitch(named: "ls-ext-p") != nil)
            #expect(try await observer.getNATRules().count == 1)
            #expect(try await observer.getStaticRoutes().count == 2)

            _ = await reconcile([web, db], on: agent)
            #expect(try await observer.getLogicalSwitch(named: "ls-ext-p") == nil)
            #expect(try await observer.getNATRules().isEmpty)
            #expect(try await observer.getStaticRoutes().map(\.ip_prefix) == ["172.16.0.0/12"])
        }
    }

    /// The site's network controller moved here from a host that has the
    /// uplink. That host is still the gateway, so taking its uplink down would
    /// cut the site's egress. No local chassis id can be read where this runs,
    /// which must not be taken for "nobody else is the gateway" either.
    @Test("An uplink pinned to another chassis is kept")
    func uplinkServedElsewhereIsKept() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let observer = try await northbound.manager()
            let web = network(UUID(), key: "p", octet: 1, externalAccess: true)
            _ = await reconcile([web], on: agent)
            try await seedUplink(on: observer, gatewayChassis: "another-host")

            _ = await reconcile([web], on: agent)

            #expect(try await observer.getLogicalSwitch(named: "ls-ext-p") != nil)
            #expect(try await observer.getLogicalRouterPort(named: "lrp-ext-p") != nil)
            #expect(try await observer.getNATRules().count == 1)
            #expect(try await observer.getStaticRoutes().count == 2)
        }
    }

    @Test("An unusable IPv6 uplink address fails only the IPv6 rule, and removes the one before it")
    func unusableIPv6AddressIsReported() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(
                uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24", externalCIDR6: "2001:db8::2/64"))
            let observer = try await northbound.manager()
            _ = try await observer.createLogicalRouter(OVNLogicalRouter(name: "lr-p"))
            func router(_ address6: String) -> DesiredRouter {
                DesiredRouter(
                    name: "lr-p", routerKey: "p", ports: [], snatSubnets: ["10.1.0.0/24", "fd00::/64"],
                    uplinkAddress: "203.0.113.18", uplinkAddress6: address6)
            }
            for subnet in ["10.1.0.0/24", "fd00::/64"] {
                try await agent.ensureSNAT(router: router("2001:db8::12"), logicalIP: subnet)
            }
            #expect(try await Set(observer.getNATRules().map(\.external_ip)) == ["203.0.113.18", "2001:db8::12"])

            let outside = router("2001:db8:1::12")
            try await agent.ensureSNAT(router: outside, logicalIP: "10.1.0.0/24")
            await #expect(throws: OVNUplinkAddressError.self) {
                try await agent.ensureSNAT(router: outside, logicalIP: "fd00::/64")
            }
            #expect(try await observer.getNATRules().map(\.external_ip) == ["203.0.113.18"])
        }
    }

    /// The rows `ensureUplink` and `ensureSNAT` write for router key `p`, seeded
    /// directly because realizing them needs a running Open vSwitch.
    private func seedUplink(on manager: OVNManager, gatewayChassis: String?) async throws {
        let managed = ["strato-managed": "true"]
        _ = try await manager.createLogicalSwitch(
            OVNLogicalSwitch(name: "ls-ext-p", external_ids: ["strato-managed": "true", "strato-role": "external"]))
        _ = try await manager.createLogicalSwitchPort(
            OVNLogicalSwitchPort(name: "ln-ext-p", portType: "localnet", external_ids: managed),
            onSwitch: "ls-ext-p")
        _ = try await manager.createLogicalSwitchPort(
            OVNLogicalSwitchPort(name: "lsp-ext-p-router", portType: "router", external_ids: managed),
            onSwitch: "ls-ext-p")
        _ = try await manager.createLogicalRouterPort(
            OVNLogicalRouterPort(
                name: "lrp-ext-p", mac: "02:00:cb:00:71:02", networks: ["203.0.113.2/24"], external_ids: managed),
            onRouter: "lr-p")
        if let gatewayChassis {
            _ = try await manager.createGatewayChassis(
                OVNGatewayChassis(
                    name: "lrp-ext-p-\(gatewayChassis)", chassis_name: gatewayChassis, priority: 1,
                    external_ids: managed),
                onRouterPort: "lrp-ext-p")
        }
        _ = try await manager.createNATRule(
            OVNNAT(natType: "snat", external_ip: "203.0.113.2", logical_ip: "10.1.0.0/24", external_ids: managed),
            onRouter: "lr-p")
        _ = try await manager.createStaticRoute(
            OVNLogicalRouterStaticRoute(ip_prefix: "0.0.0.0/0", nexthop: "203.0.113.1", external_ids: managed),
            onRouter: "lr-p")
        _ = try await manager.createStaticRoute(
            OVNLogicalRouterStaticRoute(ip_prefix: "172.16.0.0/12", nexthop: "10.1.0.9"), onRouter: "lr-p")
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
}
#endif
