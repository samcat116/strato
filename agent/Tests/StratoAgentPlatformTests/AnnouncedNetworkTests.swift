import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// STR-448: project networks that a BGP site announces.
@Suite("Announced networks")
struct AnnouncedNetworkTests {
    private static let id = UUID()

    private static func network(
        _ id: UUID = id, type: NetworkAnnouncementType = .routes, table: UInt32 = 10001,
        subnet: String? = "10.20.0.0/24", nextHop: String = "203.0.113.20", subnet6: String? = "fd20::/64",
        nextHop6: String? = "2001:db8:1::20"
    ) -> SiteUplinkAnnouncedNetwork {
        SiteUplinkAnnouncedNetwork(
            networkId: id, type: type, routeTable: table, subnet: subnet, nextHop: nextHop, subnet6: subnet6,
            nextHop6: nextHop6)
    }

    private static func site(
        _ type: SiteUplinkType = .bgp, _ networks: [SiteUplinkAnnouncedNetwork] = [network()]
    ) -> DesiredSiteUplink {
        DesiredSiteUplink(
            type: type, gatewayCIDR: "203.0.113.1/24", gatewayCIDR6: "2001:db8:1::1/64", asNumber: 64512,
            addressPools: ["203.0.113.0/24", "2001:db8:1::/64"], gatewayHosts: [], announcedNetworks: networks)
    }

    // MARK: - What the site sends

    @Test("Only a BGP site announces networks, always in the same order")
    func list() throws {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let networks = [Self.network(ids[1]), Self.network(ids[0], subnet6: nil, nextHop6: nil)]
        let list = AnnouncedNetwork.list(from: Self.site(.bgp, networks))
        #expect(list.map(\.networkID) == ids)
        #expect(list[0].routes.map(\.subnet) == ["10.20.0.0/24"])
        #expect(list[1].routes.map(\.subnet) == ["10.20.0.0/24", "fd20::/64"])
        for site in [Self.site(.lan), Self.site(.peered), nil] {
            #expect(AnnouncedNetwork.list(from: site).isEmpty)
        }
    }

    @Test("A network with a newer state than a late sync keeps its announcement, or stays without one")
    func lateSync() throws {
        let (kept, current, new) = (UUID(), UUID(), UUID())
        let previous = Self.site(.bgp, [Self.network(kept, table: 10002), Self.network(current)])
        func announced(_ late: [UUID], keeping networks: Set<UUID>) -> [UUID: Int] {
            let site = AnnouncedNetwork.keeping(
                networks, from: previous, in: Self.site(.bgp, late.map { Self.network($0) }))
            return Dictionary(
                AnnouncedNetwork.list(from: site).map { ($0.networkID, $0.routeTable) }, uniquingKeysWith: { $1 })
        }
        #expect(announced([], keeping: [kept]) == [kept: 10002])
        #expect(announced([kept, new], keeping: [kept, new]) == [kept: 10002])
        #expect(announced([new], keeping: []) == [new: 10001])
        #expect(AnnouncedNetwork.keeping([kept], from: previous, in: nil) == nil)
    }

    @Test("A network without IPv4 announces its IPv6 subnet, and nothing when that can't be used either")
    func ipv6Only() throws {
        let network = try #require(AnnouncedNetwork(Self.network(subnet: nil)))
        #expect(network.routes.map(\.subnet) == ["fd20::/64"])
        #expect(network.routes.map(\.nextHop) == ["2001:db8:1::20"])
        #expect(AnnouncedNetwork(Self.network(subnet: nil, nextHop6: nil)) == nil)
    }

    @Test("A subnet is written like the kernel and FRR print it")
    func canonicalForm() throws {
        let network = try #require(
            AnnouncedNetwork(Self.network(subnet: "10.20.0.7/24", subnet6: "FD20:0:0:0::7/64")))
        #expect(network.routes.map(\.subnet) == ["10.20.0.0/24", "fd20::/64"])
    }

    @Test(
        "A type, table or address that this agent can't use is left out",
        arguments: [
            network(type: .unspecified), network(table: 0), network(table: 254), network(table: 4200),
            network(table: 70000), network(subnet: "10.20.0.0"), network(nextHop: "gateway"),
        ])
    func unusable(network: SiteUplinkAnnouncedNetwork) {
        #expect(AnnouncedNetwork(network) == nil)
    }

    // MARK: - OVN

    @Test("Only the announced network's port redistributes, and the router names the table")
    func routerPlan() throws {
        let plan = AnnouncedNetwork.RouterPlan(AnnouncedNetwork.list(from: Self.site()))
        let port = OVNNaming.routerPortName(networkId: Self.id)
        #expect(plan.options(forPort: port) == ["dynamic-routing-redistribute": "connected"])
        #expect(plan.options(forPort: "lrp-other").isEmpty)
        #expect(
            plan.options(forRouterWith: ["lrp-other", port]) == [
                "dynamic-routing": "true", "dynamic-routing-no-learning": "true", "dynamic-routing-vrf-id": "10001",
            ])
        #expect(plan.options(forRouterWith: ["lrp-other"]).isEmpty)
        #expect(!plan.isEmpty && AnnouncedNetwork.RouterPlan([]).isEmpty)
    }

    @Test("Other options of a router stay, and old dynamic routing goes")
    func replacedOptions() {
        let old = ["dynamic_neigh_routers": "true", "dynamic-routing-redistribute": "nat", "routing-protocols": "BGP"]
        #expect(AnnouncedNetwork.options(old, replacedBy: [:]) == ["dynamic_neigh_routers": "true"])
        #expect(
            AnnouncedNetwork.options(old, replacedBy: ["dynamic-routing": "true"])
                == ["dynamic_neigh_routers": "true", "dynamic-routing": "true"])
    }

    @Test("The gateway host translates the floating IPs of an announced network")
    func centralFloatingIPs() {
        let networks = [Self.id, UUID()].map { id in
            DesiredNetworkState(
                networkId: id, name: "n", subnet: "10.20.0.0/24", gateway: "10.20.0.1", routerKey: id.uuidString,
                externalAccess: true, generation: 1,
                floatingIPs: [
                    DesiredFloatingIP(externalIP: "203.0.113.50", logicalIP: "10.20.0.5", vmId: UUID(), nicIndex: 0)
                ])
        }
        let plan = NetworkReconciler.plan(networks: networks, announced: [Self.id])
        for router in plan.routers {
            let rule = router.dnatRules[0]
            #expect((rule.logicalPort == nil) == (router.routerKey == Self.id.uuidString))
            #expect((rule.externalMAC == nil) == (rule.logicalPort == nil))
        }
    }

    // MARK: - The host

    private func conflict(addresses: [HostRouting.Address] = [], routes: [HostRouting.Route] = []) throws -> String? {
        try #require(AnnouncedNetwork(Self.network())).conflict(with: .init(addresses: addresses, routes: routes))
    }

    @Test("A subnet that the host is on itself is refused")
    func conflicts() throws {
        #expect(try conflict(addresses: [.init(device: "eth0", cidr: "10.20.0.9/32")])?.contains("10.20.0.9") == true)
        #expect(try conflict(addresses: [.init(device: "eth0", cidr: "fd20::9/64")])?.contains("fd20::9") == true)
        // The host's network, a larger one around it, and a part of it.
        for destination in ["10.20.0.0/24", "10.0.0.0/8", "10.20.0.128/25", "fd00::/8"] {
            let route = HostRouting.Route(destination: destination, device: "docker0", origin: "kernel")
            #expect(try conflict(routes: [route])?.contains("docker0") == true, "\(destination)")
        }
        // A route to a part of it from an operator, or to another host's loopback.
        for destination in ["10.20.0.64/26", "10.20.0.3"] {
            let route = HostRouting.Route(
                destination: destination, device: "eth0", gateway: "192.0.2.1", origin: "static")
            #expect(try conflict(routes: [route]) != nil, "\(destination)")
        }
        let gateway = HostRouting.Route(destination: "default", device: "eth0", gateway: "10.20.0.1", origin: "dhcp")
        #expect(try conflict(routes: [gateway])?.contains("10.20.0.1") == true)
    }

    @Test("Other networks, wider routes, and the routes of this feature are no conflict")
    func noConflict() throws {
        let routes: [HostRouting.Route] = [
            .init(destination: "default", device: "eth0", gateway: "192.0.2.1", origin: "dhcp"),
            .init(destination: "192.0.2.0/24", device: "eth0", origin: "kernel"),
            .init(destination: "10.0.0.0/8", device: "eth0", gateway: "192.0.2.1", origin: "static"),
            // Its own, and the one that the gateway host announced.
            .init(destination: "10.20.0.0/24", device: "br-ex", gateway: "203.0.113.20", origin: "83"),
            .init(destination: "10.20.0.0/24", device: "eth0", gateway: "192.0.2.1", origin: "bgp"),
        ]
        #expect(try conflict(addresses: [.init(device: "eth0", cidr: "192.0.2.7/24")], routes: routes) == nil)
    }

    private func plan(
        announced: [SiteUplinkAnnouncedNetwork] = [network()], routing: HostRouting = .init()
    ) throws -> HostUplinkPlan {
        let target = try #require(
            try HostUplinkTarget(
                site: Self.site(.bgp, announced), configured: nil, host: HostUplinkConfig(), chassis: .init()))
        var routing = routing
        routing.devices = ["eth0", "br-ex"]
        routing.routes.append(.init(destination: "default", device: "eth0", gateway: "192.0.2.1"))
        return HostUplinkPlan(
            target: target,
            state: HostUplinkState(externalIDs: [:], bridges: [.init(name: "br-ex")], devices: [:], routing: routing),
            // The kernel has IPv6.
            read: { $0 == "net/ipv6/conf/all/forwarding" ? "1" : nil })
    }

    private func routeSteps(_ steps: [HostNetworkStep]) -> [String] {
        steps.compactMap { step in
            guard case .ip(let arguments) = step, arguments.contains("route") else { return nil }
            return arguments.joined(separator: " ")
        }
    }

    private static let ownRoutes: [HostRouting.Route] = [
        .init(destination: "10.20.0.0/24", device: "br-ex", gateway: "203.0.113.20", origin: "83"),
        .init(destination: "fd20::/64", device: "br-ex", gateway: "2001:db8:1::20", origin: "83"),
    ]

    @Test("Every host gets a route to the project's router that a BGP route wins over")
    func hostRoutes() throws {
        #expect(
            routeSteps(try plan().after) == [
                "route replace 10.20.0.0/24 via 203.0.113.20 dev br-ex onlink metric 4261412864 proto 83",
                "-6 route replace fd20::/64 via 2001:db8:1::20 dev br-ex onlink metric 4261412864 proto 83",
            ])
        let settled = try plan(routing: .init(routes: Self.ownRoutes))
        #expect(routeSteps(settled.before + settled.after).isEmpty)
    }

    @Test("The routes go with the setting, and follow the router's address")
    func removedRoutes() throws {
        #expect(
            routeSteps(try plan(announced: [], routing: .init(routes: Self.ownRoutes)).before) == [
                "route del 10.20.0.0/24 via 203.0.113.20 dev br-ex",
                "-6 route del fd20::/64 via 2001:db8:1::20 dev br-ex",
            ])
        let moved = try plan(
            announced: [Self.network(nextHop: "203.0.113.21")], routing: .init(routes: Self.ownRoutes))
        #expect(routeSteps(moved.before) == ["route del 10.20.0.0/24 via 203.0.113.20 dev br-ex"])
        #expect(routeSteps(moved.after).count == 1)
    }

    @Test("A network that the host can't route is left out, and the uplink still works")
    func refusedNetwork() throws {
        let other = UUID()
        let plan = try plan(
            announced: [
                Self.network(),
                Self.network(other, subnet: "10.30.0.0/24", nextHop: "203.0.113.30", subnet6: nil, nextHop6: nil),
            ],
            routing: .init(
                addresses: [.init(device: "eth0", cidr: "10.20.0.9/24")],
                routes: [.init(destination: "10.20.0.0/24", device: "eth0", origin: "kernel")]))
        #expect(plan.problem == nil)
        #expect(plan.refused.keys.map { $0 } == [Self.id])
        #expect(plan.routed?.announced.map(\.networkID) == [other])
        #expect(routeSteps(plan.after).map { $0.contains("10.30.0.0/24") } == [true])
    }

    // MARK: - Firewall and FRR

    @Test("VMs may answer from an announced address, and not open connections with it")
    func firewall() throws {
        let uplink = try RoutedHostUplink(site: Self.site(), host: nil, chassis: .init())
        let script = UplinkFirewallRules(bridge: "br-ex", uplink: uplink, links: ["eth0"]).script
        #expect(script.contains("elements = { 10.20.0.0/24 }"))
        #expect(script.contains("elements = { fd20::/64 }"))
        #expect(!script.contains("@announced4 accept") && !script.contains("@announced6 accept"))
        #expect(script.contains("ip saddr @announced4 ct state { established, related } ct direction reply accept"))
    }

    private func frr(_ networks: [SiteUplinkAnnouncedNetwork], refused: Set<UUID> = []) throws -> [String] {
        let host = HostUplinkConfig(
            loopback: IPv4Address("10.255.0.1"), links: [try #require(UplinkLink("eth0"))])
        let config = try #require(try FRRConfig(site: Self.site(.bgp, networks), host: host, refused: refused))
        return FRRConfigRenderer.render(config, version: "10.5")
            .split(separator: "\n").map(String.init)
    }

    @Test("FRR announces the whole subnet from the project's table, and nothing else changes")
    func frrConfig() throws {
        let before = try frr([])
        let second = Self.network(
            UUID(), table: 10000, subnet: "10.30.0.0/24", subnet6: nil, nextHop6: nil)
        let after = try frr([Self.network(), second])
        #expect(before.allSatisfy(after.contains))
        let added = after.filter { !before.contains($0) }
        #expect(
            Set(added.map { $0.components(separatedBy: " permit ").last ?? $0 }) == [
                "10.20.0.0/24", "10.30.0.0/24", "fd20::/64", "  redistribute table-direct 10000",
                "  redistribute table-direct 10001",
            ])
        // For each address family, in FRR's own order.
        #expect(
            after.filter { $0.contains("table-direct") }.map { $0.suffix(5) } == [
                " 4200", "10000", "10001", " 4200", "10000", "10001",
            ])
        #expect(
            try frr([Self.network(), second], refused: [Self.id, #require(UUID(uuidString: second.networkID))])
                == before)
    }
}
