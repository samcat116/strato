import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("The shared address of a peered site")
struct SharedUplinkAddressTests {
    private let addressJSON = """
        [{"ifname":"lo","flags":["UP"],"address":"00:00:00:00:00:00",
          "addr_info":[{"local":"127.0.0.1","prefixlen":8,"scope":"host"}]},
         {"ifname":"eth0","flags":["UP"],"address":"52:54:00:00:00:01",
          "addr_info":[{"local":"192.168.50.11","prefixlen":24,"scope":"global"},
                       {"local":"2001:db8:50::11","prefixlen":64,"scope":"global"}]},
         {"ifname":"rsv0123456789","flags":["UP"],"address":"52:54:00:00:00:02",
          "addr_info":[{"local":"192.168.50.2","prefixlen":24,"scope":"global"}]}]
        """

    private func target(shared: String? = "192.168.50.10", shared6: String? = "2001:db8:50::10") throws
        -> HostUplinkTarget?
    {
        guard let shared else { return nil }
        return try HostUplinkTarget(
            site: DesiredSiteUplink(
                type: .peered, gatewayCIDR: "203.0.113.1/24", gatewayCIDR6: "2001:db8:113::1/64", asNumber: 64512,
                addressPools: ["203.0.113.0/24", "2001:db8:113::/64"], gatewayHosts: [], sharedAddress: shared,
                sharedAddress6: shared6, peerSecret: "s3cret"),
            // Not used at a peered site.
            configured: nil, host: HostUplinkConfig(loopback: IPv4Address("10.255.0.1")))
    }

    private func routing(_ devices: String = "") throws -> HostRouting {
        try HostRouting(
            addressJSON: addressJSON.dropLast() + devices + "]",
            routeJSON: [#"[{"dst":"default","gateway":"192.168.50.1","dev":"eth0"}]"#], ruleJSON: "",
            devices: ["lo", "eth0"], guestDevices: [])
    }

    private func plan(
        _ target: HostUplinkTarget?, routing: HostRouting, externalIDs: [String: String] = [:],
        settings: [String: String] = [:], hasIPv6: Bool = true
    ) -> HostUplinkPlan {
        HostUplinkPlan(
            target: target,
            state: HostUplinkState(externalIDs: externalIDs, bridges: [], devices: [:], routing: routing),
            read: { settings[$0] ?? (hasIPv6 && $0 == "net/ipv6/conf/all/forwarding" ? "1" : nil) })
    }

    private func sharedSteps(_ steps: [HostNetworkStep]) -> [HostNetworkStep] {
        steps.filter { step in
            switch step {
            case .ip(let arguments): arguments.contains { $0.hasPrefix("strato-vip") }
            case .set(let key, _): key.contains("strato-vip")
            }
        }
    }

    private static let macvlan4 = """
        ,{"ifname":"strato-vip4","link":"eth0","flags":["UP"],"address":"00:00:5e:00:01:0a",
          "addr_info":[{"local":"192.168.50.10","prefixlen":32,"scope":"global"}]}
        """
    private static let macvlan6 = """
        ,{"ifname":"strato-vip6","link":"eth0","flags":["UP"],"address":"00:00:5e:00:02:0a",
          "addr_info":[{"local":"2001:db8:50::10","prefixlen":128,"scope":"global"}]}
        """

    @Test("The devices are off until FRR turns them on, and get their settings before the address")
    func creation() throws {
        let plan = plan(try target(), routing: try routing())
        #expect(plan.problem == nil)
        #expect(plan.routed?.tunnelAddress == nil)
        #expect(plan.uplinkDevices == ["eth0"])
        let steps = sharedSteps(plan.after)
        let v4 = [
            HostNetworkStep.ip([
                "link", "add", "strato-vip4", "link", "eth0", "address", "00:00:5e:00:01:0a", "type", "macvlan",
                "mode", "bridge",
            ]),
            .ip(["link", "set", "dev", "strato-vip4", "protodown", "on"]),
            .set("net/ipv4/conf/strato-vip4/arp_ignore", "1"),
            .set("net/ipv4/conf/strato-vip4/forwarding", "1"),
            .ip(["addr", "add", "192.168.50.10/32", "dev", "strato-vip4"]),
            .ip(["link", "set", "dev", "strato-vip4", "up"]),
        ]
        #expect(Array(steps.prefix(v4.count)) == v4)
        let v6 = Array(steps.dropFirst(v4.count))
        #expect(v6.contains(.set("net/ipv4/conf/strato-vip6/arp_ignore", "1")))
        #expect(v6.contains(.set("net/ipv6/conf/strato-vip6/accept_ra", "0")))
        #expect(v6.suffix(2).first == .ip(["-6", "addr", "add", "2001:db8:50::10/128", "dev", "strato-vip6", "nodad"]))
        #expect(plan.after.contains(.set("net/ipv4/conf/eth0/arp_ignore", "1")))
        #expect(plan.after.contains(.set("net/ipv4/conf/eth0/arp_announce", "2")))
        #expect(plan.commands.contains(["set", "open_vswitch", ".", "external_ids:strato-uplink-shared-card=eth0"]))
    }

    @Test("Devices that are right are left alone, whichever host holds the address")
    func converged() throws {
        var settings: [String: String] = [:]
        for device in ["strato-vip4", "strato-vip6"] {
            settings["net/ipv4/conf/\(device)/arp_ignore"] = "1"
            settings["net/ipv4/conf/\(device)/forwarding"] = "1"
        }
        for name in ["accept_ra", "autoconf", "accept_dad"] { settings["net/ipv6/conf/strato-vip6/\(name)"] = "0" }
        let routing = try routing(Self.macvlan4 + Self.macvlan6)
        let plan = plan(
            try target(), routing: routing, externalIDs: [HostUplinkPlan.sharedCardKey: "eth0"], settings: settings)
        #expect(sharedSteps(plan.before + plan.after).isEmpty)
        #expect(!plan.commands.flatMap { $0 }.contains { $0.contains(HostUplinkPlan.sharedCardKey) })
        // The devices don't count as this host's own addresses.
        #expect(routing.ownAddresses(bridge: "br-ex").map(\.cidr) == ["192.168.50.11/24", "2001:db8:50::11/64"])
    }

    @Test("Another shared address replaces the devices, because its MAC address differs")
    func change() throws {
        let plan = plan(
            try target(shared: "192.168.50.20", shared6: "2001:db8:50::10"),
            routing: try routing(Self.macvlan4 + Self.macvlan6))
        let steps = sharedSteps(plan.after)
        #expect(steps.first == .ip(["link", "del", "dev", "strato-vip4"]))
        #expect(steps.contains(.ip(["link", "del", "dev", "strato-vip6"])))
        #expect(steps.contains(.ip(["addr", "add", "192.168.50.20/32", "dev", "strato-vip4"])))
    }

    @Test("Leaving the peered type removes the devices and gives the card its settings back")
    func removal() throws {
        let plan = plan(
            nil, routing: try routing(Self.macvlan4 + Self.macvlan6),
            externalIDs: [HostUplinkPlan.sharedCardKey: "eth0"],
            settings: [
                "net/ipv4/conf/eth0/arp_ignore": "1", "net/ipv4/conf/default/arp_ignore": "0",
                "net/ipv4/conf/eth0/arp_announce": "2", "net/ipv4/conf/default/arp_announce": "2",
            ])
        #expect(
            plan.before == [
                .ip(["link", "del", "dev", "strato-vip4"]), .ip(["link", "del", "dev", "strato-vip6"]),
                .set("net/ipv4/conf/eth0/arp_ignore", "0"),
            ])
        #expect(plan.commands == [["remove", "open_vswitch", ".", "external_ids", HostUplinkPlan.sharedCardKey]])
    }

    @Test("A site that drops IPv6 loses only that device")
    func withoutIPv6() throws {
        let plan = plan(try target(shared6: nil), routing: try routing(Self.macvlan4 + Self.macvlan6))
        #expect(sharedSteps(plan.before) == [.ip(["link", "del", "dev", "strato-vip6"])])
    }

    @Test("A host without IPv6 in its kernel takes part with IPv4 only")
    func kernelWithoutIPv6() throws {
        let plan = plan(try target(), routing: try routing(), hasIPv6: false)
        #expect(plan.problem?.contains("without IPv6") == true)
        let steps = sharedSteps(plan.after)
        #expect(steps.contains(.ip(["link", "set", "dev", "strato-vip4", "up"])))
        #expect(!steps.contains { "\($0)".contains("strato-vip6") })
    }

    @Test("A card without an address near the shared IPv6 address takes part with IPv4 only")
    func otherCardForIPv6() throws {
        // eth1 has the IPv6 network, and the hosts share both addresses on eth0.
        let eth1 = """
            ,{"ifname":"eth1","flags":["UP"],"address":"52:54:00:00:00:03",
              "addr_info":[{"local":"2001:db8:60::11","prefixlen":64,"scope":"global"}]}
            """
        let plan = plan(try target(shared6: "2001:db8:60::10"), routing: try routing(eth1 + Self.macvlan6))
        #expect(plan.problem?.contains("The network card eth0 has no address in the subnet") == true)
        #expect(sharedSteps(plan.before) == [.ip(["link", "del", "dev", "strato-vip6"])])
        #expect(sharedSteps(plan.after).contains(.ip(["link", "set", "dev", "strato-vip4", "up"])))
        #expect(!sharedSteps(plan.after).contains { "\($0)".contains("strato-vip6") })
    }

    @Test("A host in another subnet says so")
    func otherSubnet() throws {
        let plan = plan(try target(shared: "192.168.60.10", shared6: nil), routing: try routing())
        #expect(plan.problem?.contains("no address in the subnet of the site's shared address 192.168.60.10") == true)
        #expect(sharedSteps(plan.after).isEmpty)
    }

    @Test("The VRRP group is the last part of the address, and never 0")
    func routerID() throws {
        for (address, id) in [("10.0.0.254", 254), ("10.0.1.0", 255), ("10.0.0.1", 1)] {
            #expect(SharedUplinkAddress(address: try #require(IPv4Address(address))).routerID == id)
        }
    }
}
