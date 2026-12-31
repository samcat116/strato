#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// Needs no database, so it isn't part of the suite that is skipped without one.
@Suite("Announced networks")
struct AnnouncedNetworkSyncTests {
    @Test("A sync that is older than the network's state doesn't change what is announced")
    func ignoresLateAnnouncements() async throws {
        let agent = NetworkServiceLinux(logger: .init(label: "test"))
        let id = UUID()
        func sync(generation: Int64, announced: Bool) async -> [String] {
            var site = DesiredSiteUplink(
                type: .bgp, gatewayCIDR: "203.0.113.1/24", asNumber: 64512, addressPools: ["203.0.113.0/24"],
                gatewayHosts: [])
            site.announcedNetworks.values = [
                SiteUplinkAnnouncedNetwork(
                    networkId: id, type: .routes, routeTable: 10001, subnet: "10.0.0.0/24", nextHop: "203.0.113.20")
            ].filter { _ in announced }
            let network = DesiredNetworkState(
                networkId: id, name: "web", subnet: "10.0.0.0/24", gateway: "10.0.0.1", routerKey: "web",
                externalAccess: true, dhcpEnabled: true, generation: generation)
            _ = await agent.reconcileNetworks(
                [network], authoritative: true, networkController: .init(epoch: 1), securityGroups: nil,
                portMemberships: [], metadataNetworks: nil, resolverNetworks: nil, dnsZones: nil, siteUplink: site)
            return await agent.siteUplink?.announcedNetworks.values.map(\.networkID) ?? []
        }
        #expect(await sync(generation: 2, announced: true) == [id.uuidString])
        #expect(await sync(generation: 1, announced: false) == [id.uuidString])
        #expect(await sync(generation: 3, announced: false) == [])
        #expect(await sync(generation: 2, announced: true) == [])
        #expect(await sync(generation: 4, announced: true) == [id.uuidString])
    }
}

/// STR-443: the routers through which hosts announce their addresses, against a
/// real `ovsdb-server`. An advertiser's port has no address, which the
/// northbound schema of OVN 24.03 refuses, so older schemas skip this.
@Suite(
    "OVN advertiser routers", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: northboundAllowsPortsWithoutAddresses(), "needs ovsdb-server and the NB schema of OVN 26.03"))
final class OVNAdvertiserRouterTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private static func site(_ type: SiteUplinkType) -> DesiredSiteUplink {
        DesiredSiteUplink(
            type: type, gatewayCIDR: "203.0.113.1/24", gatewayCIDR6: nil, asNumber: 64512,
            addressPools: ["203.0.113.0/24"], gatewayHosts: [])
    }

    private static let projectPort = "lsp-ext-project"

    /// Runs `body` with an agent, and a manager that has added the uplink switch
    /// with the port of a project's router.
    private func withUplinkSwitch(_ body: (NetworkServiceLinux, OVNManager) async throws -> Void) async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let manager = try await northbound.manager()
            let agent = try await northbound.agent()
            _ = try await manager.createLogicalSwitch(
                OVNLogicalSwitch(
                    name: OVNNaming.uplinkSwitchName,
                    external_ids: [
                        NetworkServiceLinux.managedKey: NetworkServiceLinux.managedValue,
                        NetworkServiceLinux.externalRoleKey: "uplink",
                    ]))
            _ = try await manager.createLogicalSwitchPort(
                OVNLogicalSwitchPort(
                    name: Self.projectPort, portType: "router",
                    external_ids: [NetworkServiceLinux.managedKey: NetworkServiceLinux.managedValue]),
                onSwitch: OVNNaming.uplinkSwitchName)
            try await body(agent, manager)
        }
    }

    private func routerNames(_ manager: OVNManager) async throws -> Set<String> {
        Set(try await manager.getLogicalRouters().map(\.name))
    }

    @Test("Each host gets a router without an address on the uplink switch")
    func createsRouters() async throws {
        try await withUplinkSwitch { agent, manager in
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1", "h2"])

            #expect(try await routerNames(manager) == ["adv-h1", "adv-h2"])
            let router = try #require(await manager.getLogicalRouters().first { $0.name == "adv-h1" })
            #expect(router.options == AdvertiserRouter(chassis: "h1").options)
            let port = try #require(await manager.getLogicalRouterPort(named: "lrp-adv-h1"))
            #expect(port.networks == [])
            #expect(router.ports == [try #require(port.uuid)])
            let uplink = try #require(await manager.getLogicalSwitch(named: OVNNaming.uplinkSwitchName))
            let switchPort = try #require(await manager.getLogicalSwitchPort(named: "lsp-adv-h1-router"))
            #expect(switchPort.options == ["router-port": "lrp-adv-h1"])
            #expect(uplink.ports?.count == 3)

            // The network plan must not see them, or it would remove them.
            let topology = try await agent.observeTopology()
            #expect(topology.routerNames.isEmpty)
            #expect(topology.routerPortNames.isEmpty)
            #expect(topology.switchRouterPortNames == [Self.projectPort])
        }
    }

    @Test("A second pass keeps the same rows and repairs changed options")
    func isIdempotent() async throws {
        try await withUplinkSwitch { agent, manager in
            try await agent.reconcileAdvertiserRouters(site: Self.site(.peered), chassis: ["h1"])
            let router = try #require(await manager.getLogicalRouters().first)
            let port = try #require(await manager.getLogicalRouterPort(named: "lrp-adv-h1"))
            let switchPort = try #require(await manager.getLogicalSwitchPort(named: "lsp-adv-h1-router"))
            try await manager.updateLogicalRouter(
                uuid: try #require(router.uuid), OVNLogicalRouter(name: router.name, options: ["chassis": "h1"]))

            try await agent.reconcileAdvertiserRouters(site: Self.site(.peered), chassis: ["h1"])
            #expect(
                try await manager.getLogicalRouters().map(\.options) == [AdvertiserRouter(chassis: "h1").options])
            #expect(try await manager.getLogicalRouters().map(\.uuid) == [router.uuid])
            #expect(try await manager.getLogicalRouterPort(named: "lrp-adv-h1")?.uuid == port.uuid)
            #expect(try await manager.getLogicalSwitchPort(named: "lsp-adv-h1-router")?.uuid == switchPort.uuid)
        }
    }

    @Test("A switch port that has to be made again brings a new router port with it")
    func replacesBothPorts() async throws {
        try await withUplinkSwitch { agent, manager in
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1"])
            let port = try #require(await manager.getLogicalRouterPort(named: "lrp-adv-h1"))
            try await manager.deleteLogicalSwitchPort(named: "lsp-adv-h1-router")

            // `ovn-controller` would announce nothing if the switch's port came last.
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1"])
            #expect(try await manager.getLogicalSwitchPort(named: "lsp-adv-h1-router") != nil)
            let replaced = try #require(await manager.getLogicalRouterPort(named: "lrp-adv-h1"))
            #expect(replaced.uuid != port.uuid)
            #expect(try await manager.getLogicalRouters().map(\.ports) == [[try #require(replaced.uuid)]])
        }
    }

    @Test("A host that leaves loses its router, and a LAN site has none", arguments: [SiteUplinkType.lan, nil])
    func removesRouters(type: SiteUplinkType?) async throws {
        try await withUplinkSwitch { agent, manager in
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1", "h2"])
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h2"])
            #expect(try await routerNames(manager) == ["adv-h2"])
            #expect(try await manager.getLogicalRouterPorts().map(\.name) == ["lrp-adv-h2"])
            #expect(
                try await manager.getLogicalSwitchPorts().map(\.name).sorted() == [
                    "lsp-adv-h2-router", Self.projectPort,
                ])

            try await agent.reconcileAdvertiserRouters(site: type.map(Self.site), chassis: ["h2"])
            #expect(try await routerNames(manager).isEmpty)
            #expect(try await manager.getLogicalSwitchPorts().map(\.name) == [Self.projectPort])
        }
    }

    @Test("The advertisers and the uplink switch go when the last project leaves")
    func removesUnusedSwitch() async throws {
        try await withUplinkSwitch { agent, manager in
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1"])
            try await manager.deleteLogicalSwitchPort(named: Self.projectPort)

            // One sync removes the topology first and the advertisers after it.
            try await agent.removeExternalSwitch(name: OVNNaming.uplinkSwitchName)
            #expect(try await manager.getLogicalSwitch(named: OVNNaming.uplinkSwitchName) != nil)
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1"])
            #expect(try await routerNames(manager).isEmpty)

            // The next one can remove the switch.
            try await agent.removeExternalSwitch(name: OVNNaming.uplinkSwitchName)
            #expect(try await manager.getLogicalSwitch(named: OVNNaming.uplinkSwitchName) == nil)
        }
    }

    @Test("A floating IP's port that is created or replaced changes an advertiser router")
    func noticesFloatingIPPorts() async throws {
        try await withUplinkSwitch { agent, manager in
            func externalIDs() async throws -> [String: [String: String]] {
                Dictionary(
                    uniqueKeysWithValues: try await manager.getLogicalRouters().map {
                        ($0.name, $0.external_ids ?? [:])
                    })
            }
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "lr-a"))
            _ = try await manager.createNATRule(
                OVNNAT(
                    natType: "dnat_and_snat", external_ip: "203.0.113.101", logical_ip: "10.0.0.11",
                    external_mac: "02:01:cb:00:71:65", logical_port: "vm-1"), onRouter: "lr-a")
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1", "h2"])
            let noPort = try await externalIDs()

            // Other ports don't matter.
            func add(_ name: String) async throws {
                _ = try await manager.createLogicalSwitchPort(
                    OVNLogicalSwitchPort(name: name), onSwitch: OVNNaming.uplinkSwitchName)
            }
            try await add("vm-2")
            try await agent.refreshAnnouncedPorts()
            #expect(try await externalIDs() == noPort)

            try await add("vm-1")
            try await agent.refreshAnnouncedPorts()
            let withPort = try await externalIDs()
            #expect(withPort["adv-h1"] != noPort["adv-h1"])
            #expect(withPort["adv-h2"] == noPort["adv-h2"])

            // The controller's own pass keeps the value.
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1", "h2"])
            #expect(try await externalIDs() == withPort)

            try await manager.deleteLogicalSwitchPort(named: "vm-1")
            try await add("vm-1")
            try await agent.refreshAnnouncedPorts()
            let replaced = try await externalIDs()
            #expect(replaced["adv-h1"] != withPort["adv-h1"])
            #expect(NetworkServiceLinux.isAdvertiser(replaced["adv-h1"]))
        }
    }

    @Test("Another system's router with an advertiser's name is left alone")
    func leavesForeignRouter() async throws {
        try await withUplinkSwitch { agent, manager in
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "adv-h9", options: ["chassis": "h9"]))
            try await agent.reconcileAdvertiserRouters(site: Self.site(.bgp), chassis: ["h1"])
            try await agent.reconcileAdvertiserRouters(site: nil, chassis: [])
            #expect(try await routerNames(manager) == ["adv-h9"])
        }
    }

    @Test("An announced network's port redistributes on its project's router until it is turned off")
    func announcesNetworks() async throws {
        try await withUplinkSwitch { agent, manager in
            let managed = [NetworkServiceLinux.managedKey: NetworkServiceLinux.managedValue]
            let ids = [UUID(), UUID()]
            let ports = ids.map { OVNNaming.routerPortName(networkId: $0) }
            _ = try await manager.createLogicalRouter(
                OVNLogicalRouter(name: "lr-a", options: ["dynamic_neigh_routers": "true"], external_ids: managed))
            for (index, port) in ports.enumerated() {
                _ = try await manager.createLogicalRouterPort(
                    OVNLogicalRouterPort(
                        name: port, mac: "02:00:00:00:00:0\(index + 1)", networks: ["10.\(index).0.1/24"]),
                    onRouter: "lr-a")
            }
            func site(_ announced: [UUID], type: SiteUplinkType = .bgp) -> DesiredSiteUplink {
                DesiredSiteUplink(
                    type: type, gatewayCIDR: "203.0.113.1/24", asNumber: 64512, addressPools: ["203.0.113.0/24"],
                    gatewayHosts: [],
                    announcedNetworks: announced.map {
                        SiteUplinkAnnouncedNetwork(
                            networkId: $0, type: .routes, routeTable: 10001, subnet: "10.0.0.0/24",
                            nextHop: "203.0.113.20")
                    })
            }
            func options() async throws -> [[String: String]] {
                var result = [try await manager.getLogicalRouters().first { $0.name == "lr-a" }?.options ?? [:]]
                for port in ports { result.append(try await manager.getLogicalRouterPort(named: port)?.options ?? [:]) }
                return result
            }

            try await agent.reconcileAdvertiserRouters(site: site([ids[0]]), chassis: ["h1"])
            let on = try await options()
            #expect(
                on == [
                    [
                        "dynamic_neigh_routers": "true", "dynamic-routing": "true",
                        "dynamic-routing-no-learning": "true", "dynamic-routing-vrf-id": "10001",
                    ],
                    ["dynamic-routing-redistribute": "connected"], [:],
                ])
            try await agent.reconcileAdvertiserRouters(site: site([ids[0]]), chassis: ["h1"])
            #expect(try await options() == on)

            // Another network of the project, then none, then no BGP.
            try await agent.reconcileAdvertiserRouters(site: site([ids[1]]), chassis: ["h1"])
            #expect(try await options() == [on[0], [:], ["dynamic-routing-redistribute": "connected"]])
            let off = [["dynamic_neigh_routers": "true"], [:], [:]]
            try await agent.reconcileAdvertiserRouters(site: site([]), chassis: ["h1"])
            #expect(try await options() == off)
            try await agent.reconcileAdvertiserRouters(site: site(ids), chassis: ["h1"])
            try await agent.reconcileAdvertiserRouters(site: site(ids, type: .lan), chassis: ["h1"])
            #expect(try await options() == off)
        }
    }

    @Test("Dynamic routing that an older agent set on a project's router is taken off")
    func stripsOldDynamicRouting() async throws {
        try await withUplinkSwitch { agent, manager in
            _ = try await manager.createLogicalRouter(
                OVNLogicalRouter(
                    name: "lr-a",
                    options: [
                        "dynamic-routing": "true", "dynamic-routing-redistribute": "connected,nat",
                        "dynamic_neigh_routers": "true",
                    ],
                    external_ids: [NetworkServiceLinux.managedKey: NetworkServiceLinux.managedValue]))
            _ = try await manager.createLogicalRouterPort(
                OVNLogicalRouterPort(
                    name: "lrp-ext-a", mac: "02:00:00:00:00:01", networks: ["203.0.113.17/24"],
                    options: ["routing-protocols": "BGP", "dynamic-routing-maintain-vrf": "true"]),
                onRouter: "lr-a")

            // At a site without uplink settings too.
            try await agent.reconcileAdvertiserRouters(site: nil, chassis: [])
            #expect(try await manager.getLogicalRouters().map(\.options) == [["dynamic_neigh_routers": "true"]])
            let port = try #require(await manager.getLogicalRouterPort(named: "lrp-ext-a"))
            #expect(port.options?.isEmpty != false)
            #expect(port.networks == ["203.0.113.17/24"])
        }
    }
}

private func northboundAllowsPortsWithoutAddresses() -> Bool {
    guard RealNorthbound.isAvailable, let data = FileManager.default.contents(atPath: RealNorthbound.schema),
        let schema = try? JSONDecoder().decode(StratoShared.JSONValue.self, from: data)
    else { return false }
    let networks = schema["tables"]?["Logical_Router_Port"]?["columns"]?["networks"]
    guard case .int(0)? = networks?["type"]?["min"] else { return false }
    return true
}
#endif
