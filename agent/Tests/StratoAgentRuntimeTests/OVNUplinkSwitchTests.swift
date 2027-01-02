#if os(Linux)
import Foundation
import Logging
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-436: how project routers are connected to the provider network, against
/// a real `ovsdb-server`. Skipped without the packages that
/// `OVNTopologyHandoverFenceTests` needs.
@Suite(
    "OVN uplink switch", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNUplinkSwitchTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    /// The real adapters, except that `ensureUplink` leaves out the parts that
    /// need a running Open vSwitch: the provider bridge and the gateway chassis.
    struct Uplink: NetworkActuator {
        let agent: NetworkServiceLinux
        var physnet = "physnet-strato"
        /// Also binds the gateway to this host and sets the default route.
        var gatewayHost: String?

        func ensureUplink(for router: DesiredRouter) async throws -> UplinkState {
            let (uplink, _) = try OVNUplinkConfig(externalCIDR: "203.0.113.2/24").addressed(for: router)
            let externalIP = try #require(uplink.externalIP)
            let mac = try #require(OVNNaming.routerPortMAC(gateway: externalIP))
            try await agent.ensureExternalSwitch(for: router, physnet: physnet)
            try await agent.ensureGatewayPort(for: router, mac: mac, cidrs: [uplink.externalCIDR])
            if let gatewayHost {
                try await agent.ensureGatewayChassis(for: router, networkController: gatewayHost)
                try await agent.ensureDefaultRoute(router: router.name, nextHop: "203.0.113.1", family: .v4)
                try await agent.removeManagedDefaultRoute(router: router.name, family: .v6)
            }
            return .ready
        }

        func observeTopology() async throws -> ObservedNetworkTopology { try await agent.observeTopology() }
        func ensureSwitch(_ desired: DesiredSwitch) async throws { try await agent.ensureSwitch(desired) }
        func ensureServiceLocalPort(_ port: DesiredServiceLocalPort) async throws {
            try await agent.ensureServiceLocalPort(port)
        }
        func removeServiceLocalPort(name: String) async throws { try await agent.removeServiceLocalPort(name: name) }
        func ensureRouter(_ router: DesiredRouter) async throws { try await agent.ensureRouter(router) }
        func ensureRouterPort(_ port: DesiredRouterPort, onRouter routerName: String) async throws {
            try await agent.ensureRouterPort(port, onRouter: routerName)
        }
        func removeUplinkRoutes(for router: DesiredRouter) async throws {
            try await agent.removeUplinkRoutes(for: router)
        }
        func ensureSNAT(router: DesiredRouter, logicalIP: String) async throws {
            try await agent.ensureSNAT(router: router, logicalIP: logicalIP)
        }
        func removeSNAT(router routerName: String, logicalIP: String) async throws {
            try await agent.removeSNAT(router: routerName, logicalIP: logicalIP)
        }
        func ensureDNAT(router routerName: String, rule: DesiredDNATRule) async throws {
            try await agent.ensureDNAT(router: routerName, rule: rule)
        }
        func removeDNAT(router routerName: String, externalIP: String) async throws {
            try await agent.removeDNAT(router: routerName, externalIP: externalIP)
        }
        func removeSwitchRouterPort(name: String) async throws { try await agent.removeSwitchRouterPort(name: name) }
        func removeRouterPort(name: String) async throws { try await agent.removeRouterPort(name: name) }
        func removeExternalSwitch(name: String) async throws { try await agent.removeExternalSwitch(name: name) }
        func removeRouter(name: String) async throws { try await agent.removeRouter(name: name) }
        func removeTenantSwitch(name: String) async throws { try await agent.removeTenantSwitch(name: name) }
        func observeDNSZones() async throws -> [ObservedDNSZone] { [] }
        func ensureDNSZone(_ write: DNSZoneWrite) async throws {}
        func removeDNSZone(uuid: String) async throws {}
    }

    /// A project with one network, at `203.0.113.<address>` on the uplink.
    struct Project {
        let key: String
        let octet: Int
        let id = UUID()

        func network(_ address: Int?, moveAttempt: UInt32? = nil) -> DesiredNetworkState {
            DesiredNetworkState(
                networkId: id, name: key, subnet: "10.\(octet).0.0/24", gateway: "10.\(octet).0.1",
                routerKey: key, externalAccess: true, dhcpEnabled: true, generation: 1,
                floatingIPs: [
                    DesiredFloatingIP(
                        externalIP: "203.0.113.\(100 + octet)", logicalIP: "10.\(octet).0.5", vmId: id, nicIndex: 0)
                ],
                uplinkAddress: address.map { "203.0.113.\($0)" }, uplinkMoveAttempt: moveAttempt)
        }
    }
    let a = Project(key: "a", octet: 1)
    let b = Project(key: "b", octet: 2)

    func reconcile(_ networks: [DesiredNetworkState], on uplink: Uplink) async throws {
        let failures = try await NetworkReconciler.reconcile(
            networks: networks, actuator: uplink, logger: Logger(label: "test"))
        #expect(failures.map(\.message) == [])
    }

    /// The external side as `switch: [ports]`, leaving out the tenant switches.
    func externalSwitches(_ manager: OVNManager) async throws -> [String: Set<String>] {
        let names = Dictionary(
            uniqueKeysWithValues: try await manager.getLogicalSwitchPorts().map { ($0.uuid ?? "", $0.name) })
        return Dictionary(
            uniqueKeysWithValues: try await manager.getLogicalSwitches()
                .filter { OVNNaming.networkId(fromSwitchName: $0.name) == nil }
                .map { ($0.name, Set(($0.ports ?? []).compactMap { names[$0] })) })
    }

    @Test("Projects with their own uplink address share one switch and one localnet port")
    func projectsShareTheUplinkSwitch() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)

            try await reconcile([a.network(17), b.network(18)], on: uplink)
            #expect(
                try await externalSwitches(manager)
                    == ["ls-uplink": ["ln-uplink", "lsp-ext-a-router", "lsp-ext-b-router"]])
            for router in try await manager.getLogicalRouters() {
                #expect(router.options?["dynamic_neigh_routers"] == "true")
                #expect(router.options?["always_learn_from_arp_request"] == "false")
                #expect(router.options?["mac_binding_age_threshold"] == "120")
            }
            let port = try #require(await manager.getLogicalSwitchPort(named: "lsp-ext-a-router"))
            #expect(port.options == ["router-port": "lrp-ext-a", "nat-addresses": "router"])
            #expect(try await manager.getLogicalRouterPort(named: "lrp-ext-b")?.networks == ["203.0.113.18/24"])

            // One project goes, and the other keeps the switch until it goes too.
            try await reconcile([b.network(18)], on: uplink)
            #expect(try await externalSwitches(manager) == ["ls-uplink": ["ln-uplink", "lsp-ext-b-router"]])
            try await reconcile([], on: uplink)
            #expect(try await externalSwitches(manager).isEmpty)
        }
    }

    @Test("A routed site's default route names the port, and a LAN site's doesn't")
    func defaultRoutePort() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            try await reconcile([a.network(17)], on: Uplink(agent: agent))
            var last: String?
            for port in ["lrp-ext-a", nil] {
                for isRepeat in [false, true] {
                    try await agent.ensureDefaultRoute(
                        router: "lr-a", nextHop: "203.0.113.1", family: .v4, outputPort: port)
                    let routes = try await manager.getStaticRoutes()
                    #expect(routes.map(\.nexthop) == ["203.0.113.1"])
                    #expect((routes.first?.output_port ?? "") == port ?? "")
                    #expect((routes.first?.uuid == last) == isRepeat)
                    last = routes.first?.uuid
                }
            }
        }
    }

    /// Otherwise a VM that migrates to the gateway host sends a few packets from
    /// the project's shared address, which breaks the connections they are from.
    @Test("A floating IP's VM can't send from a host that isn't its own yet, and the drop goes with the address")
    func strayTrafficIsDropped() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)
            let theirs = "ip4.dst == 192.0.2.1"
            func expectDrops(_ expected: String...) async throws {
                #expect(try await manager.getPolicies().map(\.match).sorted() == (expected + [theirs]).sorted())
            }
            func drop(_ project: Project, port: String? = nil) -> String {
                let port = port ?? OVNNaming.vmPortName(vmId: project.id.uuidString, nicIndex: 0)
                return "ip4.src == 10.\(project.octet).0.5 && outport == \"lrp-ext-\(project.key)\" "
                    + "&& !is_chassis_resident(\"\(port)\")"
            }
            try await reconcile([a.network(17), b.network(18)], on: uplink)
            _ = try await manager.createPolicy(
                OVNLogicalRouterPolicy(priority: 7, match: theirs, action: "drop"), onRouter: "lr-a")
            try await expectDrops(drop(a), drop(b))
            let uuids = Set(try await manager.getPolicies().compactMap(\.uuid))

            // Nothing is written again while nothing changes.
            try await reconcile([a.network(17), b.network(18)], on: uplink)
            #expect(Set(try await manager.getPolicies().compactMap(\.uuid)) == uuids)

            // The address moves to another VM, then to the gateway host alone.
            func move(to port: String?) async throws {
                try await agent.ensureDNAT(
                    router: "lr-a",
                    rule: DesiredDNATRule(
                        externalIP: "203.0.113.101", logicalIP: "10.1.0.5", logicalPort: port,
                        externalMAC: port == nil ? nil : "02:01:cb:00:71:65"))
            }
            try await move(to: "vm-other")
            try await expectDrops(drop(a, port: "vm-other"), drop(b))
            try await move(to: nil)
            try await expectDrops(drop(b))

            // Detaching removes the drop, and an operator's own policy stays.
            try await move(to: "vm-other")
            try await agent.removeDNAT(router: "lr-a", externalIP: "203.0.113.101")
            try await expectDrops(drop(b))

            // An older agent removes only the NAT rule. The next pass removes the drop.
            var network = a.network(17)
            try await reconcile([network, b.network(18)], on: uplink)
            for rule in try await manager.getNATRules() where rule.external_ip == "203.0.113.101" {
                try await manager.deleteNATRule(uuid: try #require(rule.uuid))
            }
            try await expectDrops(drop(a), drop(b))
            network.floatingIPs.values = []
            try await reconcile([network, b.network(18)], on: uplink)
            try await expectDrops(drop(b))
        }
    }

    @Test("Without uplink addresses each project keeps a switch of its own")
    func noRangeKeepsOwnSwitches() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()

            try await reconcile([a.network(nil), b.network(nil)], on: Uplink(agent: agent))
            #expect(
                try await externalSwitches(manager) == [
                    "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"], "ls-ext-b": ["ln-ext-b", "lsp-ext-b-router"],
                ])
            #expect(try await manager.getLogicalRouters().allSatisfy { ($0.options ?? [:]).isEmpty })
            // Agents before STR-436 left this out, so an upgrade has to add it.
            let port = try #require(await manager.getLogicalSwitchPort(named: "lsp-ext-a-router"))
            let uuid = try #require(port.uuid)
            try await manager.updateLogicalSwitchPort(
                uuid: uuid, OVNLogicalSwitchPort(name: port.name, options: ["router-port": "lrp-ext-a"]))
            try await reconcile([a.network(nil), b.network(nil)], on: Uplink(agent: agent))
            #expect(
                try await manager.getLogicalSwitchPort(named: port.name)?.options?["nat-addresses"] == "router")
        }
    }

    @Test("A project already on its own switch stays there, and a new one joins the uplink switch")
    func existingProjectStays() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)
            try await reconcile([a.network(nil)], on: uplink)

            // The site gets a range, and with it a second project.
            for _ in 0..<2 {
                try await reconcile([a.network(17), b.network(18)], on: uplink)
                #expect(
                    try await externalSwitches(manager) == [
                        "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"],
                        "ls-uplink": ["ln-uplink", "lsp-ext-b-router"],
                    ])
            }
            #expect(try await manager.getLogicalRouterPort(named: "lrp-ext-a")?.networks == ["203.0.113.17/24"])
        }
    }

    @Test("Removing the site's range gives each project its own switch again")
    func removedRangeLeavesTheUplinkSwitch() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)
            try await reconcile([a.network(17), b.network(18)], on: uplink)

            try await reconcile([a.network(nil), b.network(nil)], on: uplink)
            #expect(
                try await externalSwitches(manager) == [
                    "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"], "ls-ext-b": ["ln-ext-b", "lsp-ext-b-router"],
                ])
            #expect(try await manager.getLogicalRouterPort(named: "lrp-ext-a")?.networks == ["203.0.113.2/24"])
        }
    }

    /// An agent from before STR-436 doesn't know the uplink switch. It must not
    /// remove it, and what it adds must not make a router look unmoved.
    @Test("The uplink switch survives a pass of an older agent")
    func olderAgentLeavesTheUplinkSwitch() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)
            try await reconcile([a.network(17)], on: uplink)

            // What it looks for when it decides what to remove, and what it creates.
            #expect(
                try await manager.getLogicalSwitch(named: "ls-uplink")?.external_ids?["strato-role"] != "external")
            let managed = ["strato-managed": "true"]
            _ = try await manager.createLogicalSwitch(
                OVNLogicalSwitch(name: "ls-ext-a", external_ids: managed.merging(["strato-role": "external"]) { $1 }))
            _ = try await manager.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "ln-ext-a", portType: "localnet", external_ids: managed),
                onSwitch: "ls-ext-a")

            try await reconcile([a.network(17)], on: uplink)
            #expect(try await externalSwitches(manager) == ["ls-uplink": ["ln-uplink", "lsp-ext-a-router"]])
        }
    }

    @Test("An operator's switch of the same name is refused, and one of their ports keeps the switch")
    func operatorObjectsAreKept() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            let uplink = Uplink(agent: agent)
            let theirs = try await manager.createLogicalSwitch(OVNLogicalSwitch(name: "ls-uplink"))

            let failures = try await NetworkReconciler.reconcile(
                networks: [a.network(17)], actuator: uplink, logger: Logger(label: "test"))
            #expect(failures.contains { $0.message.contains("ls-uplink") })
            #expect(try await externalSwitches(manager) == ["ls-uplink": []])

            try await manager.deleteLogicalSwitch(uuid: theirs)
            try await reconcile([a.network(17)], on: uplink)
            _ = try await manager.createLogicalSwitchPort(OVNLogicalSwitchPort(name: "theirs"), onSwitch: "ls-uplink")
            try await reconcile([], on: uplink)
            #expect(try await externalSwitches(manager) == ["ls-uplink": ["ln-uplink", "theirs"]])
        }
    }

    @Test("A new physical network name reaches the localnet port, and other options stay")
    func physnetChange() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            try await reconcile([a.network(17)], on: Uplink(agent: agent))
            let port = try #require(await manager.getLogicalSwitchPort(named: "ln-uplink"))
            let uuid = try #require(port.uuid)
            try await manager.updateLogicalSwitchPort(
                uuid: uuid,
                OVNLogicalSwitchPort(
                    name: "ln-uplink", options: ["network_name": "physnet-strato", "localnet_learn_fdb": "true"]))

            try await reconcile([a.network(17)], on: Uplink(agent: agent, physnet: "other"))
            #expect(
                try await manager.getLogicalSwitchPort(named: "ln-uplink")?.options
                    == ["network_name": "other", "localnet_learn_fdb": "true"])
        }
    }

    func withNorthbound(_ body: (RealNorthbound) async throws -> Void) async throws {
        try await RealNorthbound.withServer(on: group, body)
    }
}
#endif
