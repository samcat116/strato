import Foundation
import StratoShared
import Testing
@testable import StratoAgentCore

@Suite("NAT64")
struct NAT64Tests {
    @Test("Only eligible networks get DNS64 in their catch-all block")
    func dns64() throws {
        let id = UUID()
        var site = DesiredSiteUplink(type: .lan, gatewayCIDR: "192.0.2.1/24", addressPools: [], gatewayHosts: [])
        site.translation.prefix = "2001:db8:64::/96"
        site.translation.networks.values = [id.uuidString]
        func render(_ network: UUID) -> String {
            CoreDNSZoneRenderer.render(networks: [
                .init(
                    networkId: network, bindAddresses: ["fd00::1"], zones: [], upstreams: ["192.0.2.2"],
                    searchDomain: nil, dns64: .init(networkID: network, site: site))
            ]).files[0].contents
        }
        #expect(!render(id).contains("dns64"))
        site.translation.synthesize = true
        #expect(render(id).contains("prefix 2001:db8:64::/96"))
        #expect(!render(id).contains("translate_all"))
        #expect(!render(UUID()).contains("dns64"))
        site.translation.translateAll = true
        #expect(render(id).contains("translate_all"))
        site.translation.prefix = "::/0\n}"
        #expect(!render(id).contains("dns64"))
    }

    @Test("Tayga gets four workers, or fewer on a small host", arguments: [(0, 1), (1, 1), (2, 2), (4, 4), (32, 4)])
    func workers(cores: Int, workers: Int) {
        #expect(NAT64.configuration(cores: cores).contains("\nworkers \(workers)\n"))
    }

    @Test("The transit ports separate projects even with identical subnets")
    func addresses() throws {
        let a = NAT64.Port(key: "a")
        let b = NAT64.Port(key: "b")
        #expect(a.address != b.address && a.mac != b.mac)
        #expect(a.address == NAT64.Port(key: "a").address)
        let subnet = try #require(IPv6CIDR(NAT64.gateway + "/64"))
        #expect(subnet.contains(try #require(IPv6Address(a.address))))
        #expect(try #require(IPv6CIDR("64:ff9b:1::/48")).overlaps(subnet))
    }

    @Test("A withdrawn uplink drops both sides of the transit port and the shared switch")
    func withdrawal() {
        let router = DesiredRouter(name: "lr-a", routerKey: "a", ports: [], snatSubnets: ["fd12::/64"])
        let port = NAT64.Port(key: "a")
        let plan = NetworkTopologyPlan(switches: [], routers: [router], usesTranslationBridge: true)
        #expect(plan.expectedTopology.routerPortNames.contains(port.name))
        #expect(plan.expectedTopology.switchRouterPortNames.contains(port.peer))
        #expect(plan.expectedTopology.externalSwitchNames.contains(NAT64.switchName))
        let withdrawn = plan.expectedTopology(withoutUplinksOn: [router.name])
        #expect(!withdrawn.routerPortNames.contains(port.name))
        #expect(!withdrawn.switchRouterPortNames.contains(port.peer))
        #expect(!withdrawn.externalSwitchNames.contains(NAT64.switchName))
    }

    @Test("NAT64 uses public IPv4 routes and their next hops without treating an IPv6 default as IPv4")
    func egress() throws {
        var host = try HostRouting(
            addressJSON: "[]",
            routeJSON: [
                """
                [{"dst":"8.8.8.0/24","nexthops":[{"dev":"wan1"},{"dev":"wan2"}]},
                 {"dst":"1.1.1.1","dev":"wan2"},{"dst":"10.0.0.0/8","dev":"private"},
                 {"dst":"9.0.0.0/8","dev":"br-ex"},{"dst":"192.168.240.0/20","dev":"strato64"},
                 {"dst":"1.0.0.1","dev":"guest"},{"dst":"1.0.0.2","dev":"lo"}]
                """,
                #"[{"dst":"default","dev":"wan6"},{"dst":"2001:db8::/64","dev":"v6"}]"#,
            ], ruleJSON: "", devices: [], guestDevices: ["guest"])
        #expect(!NAT64.egress(host, ingress: "br-ex").hasDefault)
        host.routes.append(.init(destination: "default", device: "wan0"))
        let (links, hasDefault) = NAT64.egress(host, ingress: "br-ex")
        #expect(hasDefault)
        #expect(links == ["wan0", "wan1", "wan2"])
        let rules = try NAT64.firewall(ingress: "br-ex", addresses: [], links: links)
        let service = NAT64.service(binary: "/usr/local/bin/tayga", ingress: "br-ex", links: links)
        for link in links {
            #expect(rules.contains("\"\(link)\""))
            #expect(service.contains("/proc/sys/net/ipv4/conf/\(link)/forwarding"))
        }
    }

    @Test("Stopping turns off forwarding where Strato turned it on, also on a link that is no uplink anymore")
    func restoresForwarding() throws {
        let service = NAT64.service(binary: "/usr/local/bin/tayga", ingress: "br-ex", links: ["bond0"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nat64-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func setting(_ link: String) -> URL { root.appendingPathComponent("conf/\(link)/forwarding") }
        for link in ["eth0", "eth1", "bond0"] {
            try FileManager.default.createDirectory(
                at: setting(link).deletingLastPathComponent(), withIntermediateDirectories: true)
            try "1\n".write(to: setting(link), atomically: true, encoding: .utf8)
        }
        let markers = root.appendingPathComponent("markers")
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        // "gone" is a link that the host no longer has.
        for link in ["eth0", "bond0", "gone"] {
            try Data().write(to: markers.appendingPathComponent(link))
        }

        let line = try #require(
            service.split(separator: "\n").first { $0.contains("forwarding") && $0.contains("Stop") })
        let script = try #require(line.split(separator: "'").dropFirst().first)
            .replacingOccurrences(of: "$$", with: "$")
            .replacingOccurrences(of: NAT64.forwardingDirectory, with: markers.path)
            .replacingOccurrences(of: "/proc/sys/net/ipv4/conf", with: root.appendingPathComponent("conf").path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        let values = try ["eth0", "eth1", "bond0"].map { try String(contentsOf: setting($0), encoding: .utf8) }
        #expect(values == ["0\n", "1\n", "0\n"])
    }

    @Test("Only managed LAN translation adds the provider bridge to the host address report")
    func bridgeInventory() {
        var site = DesiredSiteUplink(type: .lan, gatewayCIDR: "192.0.2.1/24", addressPools: [], gatewayHosts: [])
        let routing = HostRouting(addresses: [
            .init(device: "br-ex", cidr: "192.0.2.3/24"), .init(device: NAT64.bridge, cidr: NAT64.gateway + "/64"),
        ])
        #expect(routing.ownAddresses(bridge: "br-ex", site: site).isEmpty)
        site.translation.managed = false
        #expect(routing.ownAddresses(bridge: "br-ex", site: site).isEmpty)
        site.translation.managed = true
        #expect(routing.ownAddresses(bridge: "br-ex", site: site).map(\.ip) == ["192.0.2.3"])
        site.uplinkType = .bgp
        #expect(routing.ownAddresses(bridge: "br-ex", site: site).isEmpty)
    }

    @Test("A host reports a public address on its loopback device, and no other one from there")
    func loopbackInventory() {
        let routing = HostRouting(addresses: [
            .init(device: "lo", cidr: "127.0.0.1/8"), .init(device: "lo", cidr: "::1/128"),
            .init(device: "lo", cidr: "198.51.100.7/32"), .init(device: "eth0", cidr: "192.0.2.3/24"),
        ])
        #expect(routing.ownAddresses(bridge: "br-ex").map(\.ip) == ["198.51.100.7", "192.0.2.3"])
    }

    @Test("Without the firewall's mark, what guests send to the prefix is refused", arguments: [NAT64.bridge, "br-ex"])
    func failsClosed(ingress: String) throws {
        let rules = try NAT64.firewall(ingress: ingress, addresses: [])
        #expect(rules.contains("iifname \"\(ingress)\" ip6 daddr \(NAT64.prefix) meta mark set meta mark | 0x10000000"))
        let unit = NAT64.service(binary: "/usr/local/bin/tayga", ingress: ingress)
        let rule = try #require(
            unit.range(
                of: "ExecStartPre=/usr/sbin/ip -6 rule add iif \(ingress) to \(NAT64.prefix) fwmark 0/0x10000000 "
                    + "priority 101 unreachable\n"))
        let route = try #require(unit.range(of: "ip -6 route add \(NAT64.prefix)"))
        #expect(rule.lowerBound < route.lowerBound)
    }

    @Test("Only live IPv4 default next hops outside the translator count")
    func defaultLinks() throws {
        let routes = """
            [{"dst":"default","dev":"eth0","flags":["linkdown"]},
             {"dst":"default","dev":"eth1","type":"unreachable"},
             {"dst":"default","dev":"eth2","protocol":"83"},
             {"dst":"default","dev":"br-ex"},
             {"dst":"default","dev":"strato64"},
             {"dst":"default","dev":"lo"},
             {"dst":"default","nexthops":[{"dev":"wan0","flags":["dead"]},{"dev":"wan1"}]},
             {"dst":"0.0.0.0/0","dev":"wan2"}]
            """
        #expect(try NAT64.defaultLinks(routes, ingress: "br-ex") == ["wan1", "wan2"])
    }

    @Test("A fresh agent can recover forwarding links only from its matching unit", arguments: [NAT64.bridge, "br-ex"])
    func restartWithoutRoute(ingress: String) throws {
        let binary = "/usr/local/bin/tayga"
        let links = ["bond0.2", "eth1"]
        let unit = NAT64.service(binary: binary, ingress: ingress, links: links)
        let running = try #require(NAT64.installedLinks(unit: unit, binary: binary, ingress: ingress))
        #expect(NAT64.links([], hasDefault: false, running: running) == links)
        #expect(NAT64.installedLinks(unit: unit, binary: binary, ingress: "other") == nil)
        #expect(NAT64.installedLinks(unit: unit + "extra", binary: binary, ingress: ingress) == nil)
        #expect(NAT64.installedLinks(unit: "foreign", binary: binary, ingress: ingress) == nil)
        let malformed = NAT64.service(binary: binary, ingress: ingress, links: ["bad*"])
        #expect(NAT64.installedLinks(unit: malformed, binary: binary, ingress: ingress) == nil)
    }

    @Test("A running translator keeps its uplinks while the default route is gone (#2299)")
    func shortRouteLoss() {
        #expect(NAT64.links([], hasDefault: false, running: ["eth1", "eth0"]) == ["eth0", "eth1"])
        #expect(NAT64.links(["eth1"], hasDefault: false, running: ["eth0", "eth1"]) == ["eth0", "eth1"])
        #expect(NAT64.links(["eth1"], hasDefault: true, running: ["eth0"]) == ["eth1"])
        #expect(NAT64.links(["eth1"], hasDefault: false, running: []) == ["eth1"])
    }

    @Test("Stopping doesn't need Tayga's program")
    func stopWithoutProgram() {
        let unit = NAT64.service(binary: "/usr/local/bin/tayga", ingress: NAT64.bridge)
        let stop = unit.split(separator: "\n").filter { $0.hasPrefix("ExecStopPost=") }
        #expect(stop.contains("ExecStopPost=-/usr/sbin/ip link delete dev strato64"))
        #expect(!stop.contains { $0.contains("tayga ") })
    }

    @Test("Overlaps include host routes and site pools but skip the translator's own routes")
    func conflict() {
        var host = HostRouting(routes: [
            .init(destination: "default", device: "eth0"),
            .init(destination: NAT64.pool, device: NAT64.device),
        ])
        #expect(NAT64.conflict(host, pools: []) == nil)
        #expect(NAT64.conflict(host, pools: ["192.168.0.0/16"]) != nil)
        host.routes.append(.init(destination: "192.168.240.33", device: "eth1"))
        #expect(NAT64.conflict(host, pools: []) == "192.168.240.33")
    }

    @Test("The firewall precedes the routes and protects every reported host on both types of bridge")
    func rules() throws {
        for bridge in [NAT64.bridge, "br-provider"] {
            let script = try NAT64.firewall(ingress: bridge, addresses: ["192.0.2.2", "192.0.2.1", "192.0.2.1"])
            #expect(script.contains("elements = { 192.0.2.1, 192.0.2.2 }"))
            #expect(script.contains("ip daddr @hosts4 counter drop"))
            #expect(script.contains("ip6 daddr 64:ff9b::/96 iifname != \"\(bridge)\" counter drop"))
            #expect(script.contains("ip daddr \(NAT64.pool) counter drop"))
            #expect(script.contains("ip saddr \(NAT64.pool) masquerade"))
        }
        #expect(throws: HostFirewallError.self) { try NAT64.firewall(ingress: "br\"*\n", addresses: []) }
        let unit = NAT64.service(binary: "/usr/local/bin/tayga", ingress: NAT64.bridge)
        #expect(unit.contains("Requires=strato-nat64-firewall.service"))
        let load = try #require(unit.range(of: "nft -f"))
        let route = try #require(unit.range(of: "route add"))
        #expect(load.lowerBound < route.lowerBound)
        #expect(NAT64.configuration(cores: 32).contains("wkpf-strict yes"))
    }

    @Test("nft accepts both NAT64 bridge configurations", .enabled(if: UplinkFirewallRulesTests.canRunNFT))
    func syntax() async throws {
        for bridge in [NAT64.bridge, "br-provider"] {
            try await UplinkFirewallRulesTests.check(
                NAT64.firewall(ingress: bridge, addresses: ["192.0.2.5"], links: ["eth1"]))
        }
    }

    @Test("An unused translator is not a missing dependency")
    func dependency() async {
        let idle = await TaygaDependencyModule(status: { .notNeeded }, version: { nil }).inspect()
        #expect(!idle.isNeeded && idle.reason == nil)
        let failure = await TaygaDependencyModule(status: { .failed("no route") }, version: { "0.9.7" }).inspect()
        #expect(failure.reason?.message == "no route" && failure.installedVersion == "0.9.7")
    }
}
