import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// STR-441: a host of a routed site, whose kernel routes between the provider
/// bridge and the upstream links.
@Suite("Routed host uplink")
struct RoutedHostUplinkTests {
    typealias State = HostUplinkState

    private let site = DesiredSiteUplink(
        type: .bgp, gatewayCIDR: "203.0.113.1/24", gatewayCIDR6: "2001:db8::1/64",
        addressPools: ["203.0.113.0/24", "198.51.100.0/28", "2001:db8::/64", "2001:db8:5::/64"], gatewayHosts: [])
    private let config = HostUplinkConfig(
        loopback: IPv4Address("10.255.0.1"), links: [UplinkLink(interface: "eth0"), UplinkLink(interface: "eth1")])

    /// A host as the plan sees it, which can also carry a plan out.
    private struct Host {
        var externalIDs = ["ovn-encap-ip": "10.1.1.1"]
        var bridges: [State.Bridge] = []
        var routing = HostRouting(
            addresses: [
                .init(device: "lo", cidr: "10.255.0.1/32"), .init(device: "eth0", cidr: "10.1.1.1/31"),
                .init(device: "eth1", cidr: "10.1.2.1/31"),
            ],
            routes: [
                .init(destination: "default", device: "eth0", gateway: "10.1.1.0"),
                .init(destination: "default", device: "eth1", gateway: "10.1.2.0"),
            ],
            devices: ["lo", "eth0", "eth1"])
        var up: Set<String> = ["lo", "eth0", "eth1"]
        /// What a device has while nobody set anything else.
        var defaults = [
            "forwarding": "0", "rp_filter": "1", "arp_ignore": "0", "arp_announce": "0", "send_redirects": "1",
            "accept_ra": "1",
        ]
        var settings: [String: String] = [:]
        var hasIPv6 = true
        /// In the order in which they were made.
        var written: [String] = []

        func read(_ key: String) -> String? {
            guard hasIPv6 || !key.hasPrefix("net/ipv6") else { return nil }
            if let value = settings[key] { return value }
            let parts = key.split(separator: "/").map(String.init)
            guard parts.count == 5 else { return "0" }
            let isDevice = ["all", "default"].contains(parts[3]) || routing.devices.contains(parts[3])
            return isDevice ? defaults[parts[4]] : nil
        }

        func plan(_ target: HostUplinkTarget?, translatorForwarding: Set<String> = []) -> HostUplinkPlan {
            let devices = routing.devices.map { name in
                (
                    name,
                    State.Device(
                        isUp: up.contains(name), isLoopback: name == "lo",
                        addresses: routing.addresses.filter { $0.device == name }.map(\.ip),
                        routes: routing.routes.filter { $0.device == name }.map(\.destination))
                )
            }
            return HostUplinkPlan(
                target: target,
                state: State(
                    externalIDs: externalIDs, bridges: bridges, devices: Dictionary(uniqueKeysWithValues: devices),
                    routing: routing),
                translatorForwarding: translatorForwarding, read: read)
        }

        mutating func apply(_ plan: HostUplinkPlan) {
            plan.before.forEach { run($0) }
            for command in plan.commands.flatMap({ $0.split(separator: "--").map(Array.init) }) { ovs(command) }
            plan.after.forEach { run($0) }
        }

        private mutating func ovs(_ command: [String]) {
            func pair(_ text: String) -> (String, String) {
                let parts = text.split(separator: "=", maxSplits: 1).map(String.init)
                let key = parts[0].split(separator: ":", maxSplits: 1).last.map(String.init) ?? parts[0]
                return (key, parts[1])
            }
            func edit(_ name: String, _ change: (inout [String: String], inout [String: String]) -> Void) {
                guard let index = bridges.firstIndex(where: { $0.name == name }) else { return }
                var ids = bridges[index].externalIDs
                var other = bridges[index].otherConfig
                change(&ids, &other)
                bridges[index] = .init(name: name, externalIDs: ids, otherConfig: other, ports: bridges[index].ports)
            }
            let command = command.filter { !$0.hasPrefix("-") }
            switch (command.first, command.dropFirst().first) {
            case ("add-br", let name?):
                bridges.append(
                    .init(name: name, ports: [.init(name: name, interfaces: [.init(name: name, type: "internal")])]))
                routing.devices.insert(name)
            case ("del-br", let name?):
                bridges.removeAll { $0.name == name }
                routing.devices.remove(name)
                routing.addresses.removeAll { $0.device == name }
                routing.routes.removeAll { $0.device == name }
                settings = settings.filter { !$0.key.contains("/\(name)/") }
                up.remove(name)
            case ("set", "bridge"?):
                let (key, value) = pair(command[3])
                edit(command[2]) { ids, other in
                    if command[3].hasPrefix("external_ids") { ids[key] = value } else { other[key] = value }
                }
            case ("remove", "bridge"?):
                edit(command[2]) { ids, other in
                    if command[3] == "external_ids" { ids[command[4]] = nil } else { other[command[4]] = nil }
                }
            case ("set", "open_vswitch"?):
                let (key, value) = pair(command[3])
                externalIDs[key] = value
            case ("remove", "open_vswitch"?):
                externalIDs[command[4]] = nil
            default:
                Issue.record("unexpected command \(command)")
            }
        }

        private mutating func run(_ step: HostNetworkStep) {
            switch step {
            case .set(let key, let value):
                #expect(read(key) != nil && read(key) != value, "\(key) is written without need")
                if key.hasSuffix("all/forwarding") {
                    // As the kernel does it: every device gets the new value.
                    let prefix = key.dropLast("all/forwarding".count)
                    for device in routing.devices { settings["\(prefix)\(device)/forwarding"] = value }
                }
                settings[key] = value
                written.append(key)
            case .ip(let arguments):
                let words = arguments.filter { $0 != "-6" }
                switch (words[0], words[1]) {
                case ("link", _): up.insert(words[3])
                case ("addr", "replace"):
                    let address = HostRouting.Address(device: words[4], cidr: words[2])
                    routing.addresses.append(address)
                    // The kernel adds this one by itself.
                    let subnet =
                        IPv4CIDR(words[2]).map { "\($0.networkAddress)/\($0.prefix)" }
                        ?? IPv6CIDR(words[2])!.description
                    routing.routes.append(.init(destination: subnet, device: words[4], origin: "kernel"))
                case ("addr", "del"):
                    routing.addresses.removeAll { $0.cidr == words[2] && $0.device == words[4] }
                    routing.routes.removeAll { $0.device == words[4] && $0.origin == "kernel" }
                case ("route", "replace"):
                    routing.routes.append(.init(destination: words[2], device: words[4], origin: words[6]))
                case ("route", "del"):
                    routing.routes.removeAll { $0.destination == words[2] && $0.device == words[4] }
                case ("rule", "add"): routing.isolatedDevices.insert(words[3])
                default: Issue.record("unexpected step \(arguments)")
                }
            }
        }
    }

    private func target(
        _ site: DesiredSiteUplink? = nil, _ config: HostUplinkConfig? = nil, chassis: OVNChassisConfig = .init()
    ) throws -> HostUplinkTarget {
        try #require(
            try HostUplinkTarget(
                site: site ?? self.site, configured: nil, host: config ?? self.config, chassis: chassis))
    }

    private func lan() throws -> HostUplinkTarget {
        var site = site
        site.uplinkType = .lan
        return try target(site, HostUplinkConfig())
    }

    // MARK: - Setting up

    @Test("A bare host gets the gateway on its bridge, routes to the ranges, and forwarding")
    func setsUp() throws {
        var host = Host()
        let plan = host.plan(try target())
        #expect(plan.problem == nil && plan.before.isEmpty)
        #expect(plan.uplinkDevices == ["eth0", "eth1"])
        host.apply(plan)

        let bridge = try #require(host.bridges.first)
        #expect(bridge.name == "br-ex" && bridge.otherConfig == ["hwaddr": "02:04:cb:00:71:01"])
        #expect(host.up.contains("br-ex"))
        #expect(
            host.routing.addresses.filter { $0.device == "br-ex" }.map(\.cidr) == ["203.0.113.1/24", "2001:db8::1/64"])
        // The bridge's own subnets need no route.
        #expect(
            host.routing.routes.filter { $0.device == "br-ex" && $0.origin == "83" }.map(\.destination)
                == ["198.51.100.0/28", "2001:db8:5::/64"])
        for device in ["br-ex", "eth0", "eth1"] {
            #expect(host.read("net/ipv4/conf/\(device)/forwarding") == "1")
            #expect(host.read("net/ipv4/conf/\(device)/rp_filter") == "2")
        }
        // Not the host-wide one: it would let every other device forward too.
        #expect(host.read("net/ipv4/conf/all/forwarding") == "0")
        #expect(host.read("net/ipv4/conf/lo/forwarding") == "0")
        #expect(host.read("net/ipv4/fib_multipath_hash_policy") == "1")
        #expect(host.externalIDs["ovn-encap-ip"] == "10.255.0.1")
        #expect(host.externalIDs["ovn-monitor-all"] == "true")

        let again = host.plan(try target())
        #expect(again.isEmpty && again.problem == nil, "\(again)")
    }

    @Test("Devices that listen to router advertisements still do once the host forwards IPv6")
    func routerAdvertisements() throws {
        var host = Host()
        host.settings["net/ipv6/conf/eth1/accept_ra"] = "0"
        host.apply(host.plan(try target()))
        #expect(host.read("net/ipv6/conf/eth0/accept_ra") == "2")
        #expect(host.read("net/ipv6/conf/eth1/accept_ra") == "0")
        #expect(host.read("net/ipv6/conf/br-ex/accept_ra") == "0")
        let forwarding = try #require(host.written.firstIndex(of: "net/ipv6/conf/all/forwarding"))
        #expect(try #require(host.written.firstIndex(of: "net/ipv6/conf/eth0/accept_ra")) < forwarding)
    }

    @Test("DNS resolver ports are cut off from IPv6 forwarding before the host starts it")
    func resolverPortsAreIsolated() throws {
        var host = Host()
        host.routing.devices.insert("rsv1")
        host.routing.guestDevices = ["rsv1"]
        let after = host.plan(try target()).after
        let rule = try #require(after.firstIndex(of: .ip(HostNetworkStep.isolateIPv6("rsv1"))))
        let forwarding = try #require(after.firstIndex(of: .set("net/ipv6/conf/all/forwarding", "1")))
        #expect(rule < forwarding)
        host.apply(host.plan(try target()))
        #expect(host.plan(try target()).isEmpty)
    }

    @Test("A site without IPv6 changes no IPv6 setting but the bridge's own")
    func ipv4Only() throws {
        var site = site
        site = DesiredSiteUplink(
            type: .peered, gatewayCIDR: "203.0.113.1/24", addressPools: ["203.0.113.0/24"], gatewayHosts: [])
        var host = Host()
        host.apply(host.plan(try target(site)))
        #expect(host.written.filter { $0.contains("ipv6") } == ["net/ipv6/conf/br-ex/accept_ra"])
        #expect(host.plan(try target(site)).isEmpty)
    }

    @Test("A host without IPv6 in its kernel gets IPv4, and says so when the site has more", arguments: [true, false])
    func kernelWithoutIPv6(isDualStack: Bool) throws {
        let site =
            isDualStack
            ? site
            : DesiredSiteUplink(
                type: .bgp, gatewayCIDR: "203.0.113.1/24", addressPools: ["203.0.113.0/24"], gatewayHosts: [])
        var host = Host()
        host.hasIPv6 = false
        let plan = host.plan(try target(site))
        #expect((plan.problem?.contains("without IPv6") == true) == isDualStack)
        // Setting up anything of IPv6 would fail, and stop the rest.
        host.apply(plan)
        #expect(!host.written.contains { $0.contains("ipv6") })
        #expect(host.routing.addresses.filter { $0.device == "br-ex" }.map(\.cidr) == ["203.0.113.1/24"])
        #expect(!host.routing.routes.contains { $0.destination.contains(":") })
        #expect(host.read("net/ipv4/conf/br-ex/forwarding") == "1")
        #expect(host.plan(try target(site)).isEmpty)
        host.apply(host.plan(nil))
        #expect(host.bridges.isEmpty)
    }

    @Test("Without links in the configuration, the default routes name them")
    func linksFromDefaultRoutes() throws {
        var host = Host()
        host.routing.routes.removeAll { $0.device == "eth1" }
        #expect(host.plan(try target(nil, HostUplinkConfig())).uplinkDevices == ["eth0"])
        host.routing.routes = []
        let plan = host.plan(try target(nil, HostUplinkConfig()))
        #expect(plan.problem?.contains("no default route") == true)
    }

    @Test("A new gateway or range replaces the old ones")
    func changedSite() throws {
        var host = Host()
        host.apply(host.plan(try target()))
        let moved = DesiredSiteUplink(
            type: .bgp, gatewayCIDR: "192.0.2.1/25", addressPools: ["192.0.2.0/25", "198.51.100.16/28"],
            gatewayHosts: [])
        host.apply(host.plan(try target(moved)))
        #expect(host.routing.addresses.filter { $0.device == "br-ex" }.map(\.cidr) == ["192.0.2.1/25"])
        #expect(
            host.routing.routes.filter { $0.device == "br-ex" && $0.origin == "83" }.map(\.destination)
                == ["198.51.100.16/28"])
        #expect(host.bridges.first?.otherConfig == ["hwaddr": "02:04:c0:00:02:01"])
        #expect(host.plan(try target(moved)).isEmpty)
    }

    // MARK: - The tunnel address

    @Test("Tunnels move to the loopback, and back to the address they had")
    func tunnelAddress() throws {
        var host = Host()
        host.apply(host.plan(try target()))
        #expect(host.externalIDs[HostUplinkPlan.tunnelKey] == "10.255.0.1/10.1.1.1")

        host.routing.addresses.append(.init(device: "lo", cidr: "10.255.0.9/32"))
        let renumbered = HostUplinkConfig(loopback: IPv4Address("10.255.0.9"), links: config.links)
        host.apply(host.plan(try target(nil, renumbered)))
        #expect(host.externalIDs[HostUplinkPlan.tunnelKey] == "10.255.0.9/10.1.1.1")

        host.apply(host.plan(try lan()))
        #expect(host.externalIDs["ovn-encap-ip"] == "10.1.1.1")
        #expect(host.externalIDs[HostUplinkPlan.tunnelKey] == nil)
    }

    @Test("A tunnel address that the operator set stays, and so does one that the host lacks the loopback for")
    func tunnelAddressIsKept() throws {
        var host = Host()
        host.apply(host.plan(try target(chassis: OVNChassisConfig(encapIP: "10.1.1.1"))))
        #expect(host.externalIDs["ovn-encap-ip"] == "10.1.1.1")

        host = Host()
        host.routing.addresses.removeFirst()
        let plan = host.plan(try target())
        #expect(plan.problem?.contains("10.255.0.1") == true)
        // Everything else is set up, so it works as soon as the address is there.
        #expect(plan.routed != nil)
        host.apply(plan)
        #expect(host.externalIDs["ovn-encap-ip"] == "10.1.1.1")
    }

    // MARK: - What stands in the way

    private func bridge(
        _ card: String? = nil, otherConfig: [String: String] = [:], isOurs: Bool = false
    ) -> State.Bridge {
        .init(
            name: "br-ex", otherConfig: otherConfig,
            ports: [.init(name: "br-ex", interfaces: [.init(name: "br-ex", type: "internal")])]
                + (card.map {
                    [
                        .init(
                            name: $0, externalIDs: isOurs ? [HostUplinkPlan.cardKey: "up"] : [:],
                            interfaces: [.init(name: $0)])
                    ]
                } ?? []))
    }

    @Test("An operator's card on the bridge blocks the uplink, and the agent's own card leaves it")
    func cardOnTheBridge() throws {
        var host = Host()
        host.routing.devices.formUnion(["br-ex", "eth2"])
        host.bridges = [bridge("eth2")]
        let blocked = host.plan(try target())
        #expect(blocked.problem?.contains("eth2") == true)
        #expect(blocked.routed == nil && blocked.after.isEmpty)

        host.bridges = [bridge("eth2", isOurs: true)]
        let plan = host.plan(try target())
        #expect(plan.problem == nil)
        #expect(plan.commands.contains(["--if-exists", "del-port", "br-ex", "eth2"]))
    }

    @Test("A host whose own card was moved to the bridge keeps its connection, and the problem names the way back")
    func movedCard() throws {
        var host = Host()
        host.routing.devices.formUnion(["br-ex", "eth2"])
        host.bridges = [
            .init(
                name: "br-ex", externalIDs: [HostUplinkMovePlan.moveKey: "M"],
                otherConfig: ["hwaddr": "02:aa:00:00:00:01"], ports: bridge("eth2").ports)
        ]
        host.routing.addresses.append(.init(device: "br-ex", cidr: "192.0.2.50/24"))
        host.routing.routes.append(.init(destination: "default", device: "br-ex", gateway: "192.0.2.1"))
        let plan = host.plan(try target())
        #expect(plan.problem?.contains("host-uplink undo") == true)
        #expect(plan.routed == nil && plan.before.isEmpty && plan.after.isEmpty)
        #expect(!plan.commands.joined().contains { $0.contains("hwaddr") || $0 == "del-port" || $0 == "del-br" })
    }

    @Test("An operator's MAC address on the bridge is reported and not replaced")
    func operatorsMACAddress() throws {
        var host = Host()
        host.routing.devices.insert("br-ex")
        host.bridges = [bridge(otherConfig: ["hwaddr": "02:aa:00:00:00:01"])]
        let plan = host.plan(try target())
        #expect(plan.problem?.contains("02:aa:00:00:00:01") == true)
        #expect(!plan.commands.joined().contains { $0.contains("hwaddr") })
    }

    @Test("A site range that the host itself lives in is refused")
    func rangeConflict() throws {
        var host = Host()
        host.routing.addresses.append(.init(device: "eth0", cidr: "198.51.100.3/28"))
        var plan = host.plan(try target())
        #expect(plan.problem?.contains("198.51.100.3") == true && plan.routed == nil)

        host = Host()
        host.routing.routes[0] = .init(destination: "default", device: "eth0", gateway: "203.0.113.254")
        plan = host.plan(try target())
        #expect(plan.problem?.contains("203.0.113.254") == true && plan.routed == nil)
    }

    @Test("A conflict that appears later takes the gateway off the host again")
    func laterConflict() throws {
        var host = Host()
        host.apply(host.plan(try target()))
        host.routing.addresses.append(.init(device: "eth0", cidr: "203.0.113.7/24"))
        host.apply(host.plan(try target()))
        #expect(!host.routing.addresses.contains { $0.device == "br-ex" })
        #expect(host.read("net/ipv4/conf/eth0/forwarding") == "0")
        // Traffic between VMs has nothing to do with it.
        #expect(host.externalIDs["ovn-encap-ip"] == "10.255.0.1")
    }

    @Test("A link that doesn't exist is reported, and the others are used")
    func missingLink() throws {
        var host = Host()
        host.routing.devices.remove("eth1")
        let plan = host.plan(try target())
        #expect(plan.problem?.contains("eth1") == true)
        #expect(plan.uplinkDevices == ["eth0"])
    }

    // MARK: - Undoing it

    @Test("A site that becomes a LAN keeps the bridge without the gateway")
    func becomesLAN() throws {
        var host = Host()
        host.apply(host.plan(try target()))
        let plan = host.plan(try lan())
        // The gateway's address goes before a card can join the bridge.
        #expect(plan.before.contains(.ip(["addr", "del", "203.0.113.1/24", "dev", "br-ex"])))
        host.apply(plan)
        let bridge = try #require(host.bridges.first)
        #expect(bridge.otherConfig.isEmpty && bridge.externalIDs == [HostUplinkPlan.bridgeKey: "true"])
        #expect(!host.routing.addresses.contains { $0.device == "br-ex" })
        #expect(!host.routing.routes.contains { $0.device == "br-ex" })
        for key in HostNetworkStep.bridgeSettings {
            // This one follows the host-wide value, which stays.
            #expect(host.read(key("br-ex")) == host.read(key("default")))
        }
        #expect(host.plan(try lan()).isEmpty)
    }

    @Test("Without a target the bridge goes, and what other traffic may depend on stays")
    func undo() throws {
        var host = Host()
        let before = host
        host.apply(host.plan(try target()))
        host.apply(host.plan(nil))
        #expect(host.bridges.isEmpty && host.externalIDs == before.externalIDs)
        #expect(host.routing == before.routing)
        for device in ["eth0", "eth1"] {
            for key in HostNetworkStep.linkSettings { #expect(host.read(key(device)) == before.read(key(device))) }
        }
        // Turning it off would reset every device of the host.
        #expect(host.read("net/ipv6/conf/all/forwarding") == "1")
        #expect(host.plan(nil).isEmpty)
    }

    @Test("The bridge stays while the host uses it for something else")
    func bridgeInUse() throws {
        var host = Host()
        host.apply(host.plan(try target()))
        host.routing.routes.append(.init(destination: "192.0.2.0/24", device: "br-ex", origin: "static"))
        host.apply(host.plan(nil))
        #expect(host.bridges.map(\.name) == ["br-ex"])
        #expect(!host.routing.addresses.contains { $0.device == "br-ex" })
    }

    @Test("LAN NAT64 hands forwarding to the routed uplink before Tayga stops")
    func translatorForwardingHandoff() throws {
        var host = Host()
        host.apply(host.plan(try lan()))
        host.settings["net/ipv4/conf/eth0/forwarding"] = "1"  // Tayga enabled it.
        host.settings["net/ipv4/conf/eth1/forwarding"] = "1"  // The operator enabled it.
        let markers: Set<String> = ["eth0", "other"]
        let plan = host.plan(try target(), translatorForwarding: markers)
        #expect(plan.adoptedForwarding == ["eth0"])
        host.apply(plan)
        // If interrupted after writing OVS, the next plan must still claim the marker.
        #expect(!host.plan(try target(), translatorForwarding: markers).isEmpty)
        for link in markers.subtracting(plan.adoptedForwarding) {
            host.settings["net/ipv4/conf/\(link)/forwarding"] = "0"
        }
        #expect(host.read("net/ipv4/conf/eth0/forwarding") == "1")
        #expect(host.externalIDs[HostUplinkPlan.forwardingKey] == "br-ex,eth0")
        #expect(host.plan(try target()).isEmpty)
        host.apply(host.plan(nil))
        #expect(host.read("net/ipv4/conf/eth0/forwarding") == "0")
        #expect(host.read("net/ipv4/conf/eth1/forwarding") == "1")
    }

    @Test("A device that forwarded before the agent came goes on doing so")
    func operatorsForwarding() throws {
        var host = Host()
        host.settings["net/ipv4/conf/eth0/forwarding"] = "1"
        host.apply(host.plan(try target()))
        #expect(host.externalIDs[HostUplinkPlan.forwardingKey] == "br-ex,eth1")
        host.apply(host.plan(nil))
        #expect(host.read("net/ipv4/conf/eth0/forwarding") == "1")
        #expect(host.read("net/ipv4/conf/eth1/forwarding") == "0")
    }

    // MARK: - Details

    @Test("The announcements carry the gateway's MAC address in a form that OVN learns from")
    func announcements() throws {
        let frames = try #require(target().routed).announcements
        let mac = "0204cb007101"
        #expect(
            frames[0] == "ffffffffffff\(mac)0806" + "0001080006040002" + "\(mac)cb007101" + "ffffffffffffcb007101")
        // The whole pseudo-header and message add up to zero with the checksum.
        let bytes = stride(from: 0, to: frames[1].count, by: 2).map { offset in
            let start = frames[1].index(frames[1].startIndex, offsetBy: offset)
            return UInt8(frames[1][start..<frames[1].index(start, offsetBy: 2)], radix: 16)!
        }
        #expect(bytes.count == 14 + 40 + 32)
        #expect(RoutedHostUplink.checksum(Array(bytes[22..<54]) + [0, 0, 0, 32, 0, 0, 0, 58] + bytes[54...]) == 0)
        #expect(frames[1].hasSuffix("0201\(mac)"))
        let ipv4Only = RoutedHostUplink(gateway: IPv4CIDR("203.0.113.1/24")!)
        #expect(ipv4Only.announcements.count == 1)
    }

    @Test("The host's routing is read from ip's JSON")
    func readsRouting() throws {
        let routing = try HostRouting(
            addressJSON: """
                [{"ifname":"lo","addr_info":[{"local":"10.255.0.1","prefixlen":32,"scope":"global"}]},{},
                 {"ifname":"eth0","addr_info":[{"local":"10.1.1.1","prefixlen":31,"scope":"global"},
                  {"local":"fe80::1","prefixlen":64,"scope":"link"}]}]
                """,
            routeJSON: [
                """
                [{"dst":"default","protocol":"bgp","nexthops":[{"gateway":"10.1.1.0","dev":"eth0"},
                  {"via":{"family":"inet6","host":"fe80::2"},"dev":"eth1"}]},
                 {"dst":"198.51.100.0/28","dev":"br-ex","protocol":"83","scope":"link"}]
                """, "\n",
            ],
            ruleJSON: """
                [{"priority":0,"src":"all","table":"local"},
                 {"priority":100,"src":"all","iif":"rsv1","action":"prohibit"}]
                """, devices: ["lo"], guestDevices: ["rsv1", "rsv2"])
        #expect(
            routing.addresses == [
                .init(device: "lo", cidr: "10.255.0.1/32"), .init(device: "eth0", cidr: "10.1.1.1/31"),
            ])
        #expect(routing.routes.map(\.device) == ["eth0", "eth1", "br-ex"])
        #expect(routing.routes.last?.origin == HostNetworkStep.routeOrigin)
        #expect(routing.isolatedDevices == ["rsv1"])
    }
}
