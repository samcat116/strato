import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("FRR config")
struct FRRConfigTests {
    private let version = FRRVersion(major: 10, minor: 5)

    private func site(
        _ type: SiteUplinkType = .bgp, asNumber: UInt32? = 64512, pools: [String] = ["203.0.113.0/24"]
    ) -> DesiredSiteUplink {
        DesiredSiteUplink(
            type: type, gatewayCIDR: "203.0.113.1/24", asNumber: asNumber, addressPools: pools, gatewayHosts: [])
    }

    private func host(_ links: [String] = ["eth0", "eth1"], loopback6: String? = nil) throws -> HostUplinkConfig {
        HostUplinkConfig(
            loopback: IPv4Address("10.255.0.1"), loopback6: loopback6.flatMap(IPv6Address.init),
            links: try links.map { try #require(UplinkLink($0)) })
    }

    private func render(
        _ site: DesiredSiteUplink, _ host: HostUplinkConfig, version: FRRVersion? = nil
    ) throws -> [String] {
        let config = try #require(try FRRConfig(site: site, host: host))
        return FRRConfigRenderer.render(config, version: version ?? self.version)
            .split(separator: "\n").map(String.init)
    }

    @Test("Each link gets a session without addresses, with BFD and timers of its own")
    func unnumbered() throws {
        let lines = try render(site(), host())
        for link in ["eth0", "eth1"] {
            #expect(lines.contains("interface \(link)"))
            #expect(lines.contains(" neighbor \(link) interface remote-as external"))
            #expect(lines.contains(" neighbor \(link) bfd"))
            #expect(lines.contains(" neighbor \(link) timers 3 9"))
            #expect(lines.contains("  neighbor \(link) activate"))
            #expect(lines.contains("  neighbor \(link) route-map STRATO-OUT4 out"))
        }
        #expect(lines.contains("router bgp 64512"))
        #expect(lines.contains(" bgp bestpath as-path multipath-relax"))
        #expect(lines.contains("  network 10.255.0.1/32"))
        #expect(lines.contains("  redistribute table-direct 4200"))
    }

    @Test("Giving a site its first IPv6 pool only changes the filter, so no session is reset")
    func firstIPv6Pool() throws {
        let before = try render(site(), host())
        let after = try render(site(pools: ["203.0.113.0/24", "2001:db8:113::/64"]), host())
        #expect(before.allSatisfy(after.contains))
        #expect(after.filter { !before.contains($0) }.allSatisfy { $0.hasPrefix("ipv6 prefix-list STRATO-OUT6 ") })
    }

    @Test("A host whose links only carry IPv4 gets no IPv6 settings")
    func ipv4Only() throws {
        let lines = try render(site(), host(["eth0=192.0.2.1"]))
        #expect(!lines.contains { $0.contains("ipv6") || $0.contains("STRATO-OUT6") })
    }

    @Test("Only this host's loopback, single pool addresses and local routes may go out")
    func outboundFilter() throws {
        let lines = try render(
            site(pools: ["203.0.113.7/24", "198.51.100.9/32", "2001:db8:113::/64"]), host(loopback6: "2001:db8:255::1"))
        let permitted = lines.filter { $0.contains("prefix-list") && $0.contains(" seq ") }
            .compactMap { $0.components(separatedBy: " permit ").last }
        #expect(
            Set(permitted) == [
                "10.255.0.1/32", "203.0.113.0/24 ge 32", "198.51.100.9/32", "2001:db8:255::1/128",
                "2001:db8:113::/64 ge 128",
            ])
        #expect(lines.contains("bgp as-path access-list STRATO-LOCAL seq 5 permit ^$"))
        #expect(lines.filter { $0 == " match as-path STRATO-LOCAL" }.count == 2)
    }

    @Test("A new pool doesn't renumber the others, and their order doesn't matter")
    func stableFilter() throws {
        let before = try render(site(pools: ["203.0.113.0/24", "198.51.100.0/24"]), host())
        #expect(try render(site(pools: ["198.51.100.0/24", "203.0.113.0/24"]), host()) == before)
        let after = try render(site(pools: ["192.0.2.0/24", "203.0.113.0/24", "198.51.100.0/24"]), host())
        #expect(after.filter { !before.contains($0) }.count == 1)
        #expect(before.allSatisfy(after.contains))
    }

    @Test("A neighbor's address replaces the session over the link, for its own address family")
    func numbered() throws {
        let lines = try render(
            site(pools: ["203.0.113.0/24", "2001:db8:113::/64"]),
            host(["eth0=192.0.2.1", "eth1=2001:db8::1"]))
        #expect(!lines.contains { $0.hasPrefix("interface eth") })
        #expect(lines.contains(" neighbor 192.0.2.1 remote-as external"))
        #expect(lines.contains(" neighbor 2001:db8::1 remote-as external"))
        let families = lines.split(separator: " !").suffix(2).map(Array.init)
        #expect(families[0].filter { $0.hasSuffix(" activate") } == ["  neighbor 192.0.2.1 activate"])
        #expect(families[1].filter { $0.hasSuffix(" activate") } == ["  neighbor 2001:db8::1 activate"])
    }

    @Test("FRR before 10.4 doesn't get a line it can't read")
    func olderRelease() throws {
        let line = " no neighbor eth0 capability link-local"
        #expect(try render(site(), host()).contains(line))
        #expect(try !render(site(), host(), version: FRRVersion(major: 10, minor: 3)).contains(line))
    }

    @Test("Sites that aren't BGP sites have no config")
    func otherSites() throws {
        #expect(try FRRConfig(site: nil, host: host()) == nil)
        #expect(try FRRConfig(site: site(.lan), host: host()) == nil)
        #expect(try FRRConfig(site: site(.peered), host: host()) == nil)
    }

    @Test("Settings that can't work are refused")
    func refusals() throws {
        let host = try host()
        #expect(throws: FRRConfigError.missingASNumber) { try FRRConfig(site: site(asNumber: nil), host: host) }
        #expect(throws: FRRConfigError.missingLoopback) {
            try FRRConfig(site: site(), host: HostUplinkConfig(links: host.links))
        }
        #expect(throws: FRRConfigError.missingLinks) { try FRRConfig(site: site(), host: self.host([])) }
        #expect(throws: FRRConfigError.noIPv4Neighbor) {
            try FRRConfig(site: site(), host: self.host(["eth0=2001:db8::1"]))
        }
        #expect(throws: FRRConfigError.repeatedNeighbor) {
            try FRRConfig(site: site(), host: self.host(["eth0=192.0.2.1", "eth1=192.0.2.1"]))
        }
        #expect(throws: FRRConfigError.linkLocalNeighbor("eth1")) {
            try FRRConfig(site: site(), host: self.host(["eth0", "eth1=fe80::1"]))
        }
        #expect(throws: FRRConfigError.invalidPool("nonsense")) {
            try FRRConfig(site: site(pools: ["nonsense"]), host: host)
        }
    }

    @Test("IPv6 addresses that no link can announce are noticed")
    func unannouncedIPv6() throws {
        let config = try FRRConfig(site: site(pools: ["2001:db8:113::/64"]), host: host(["eth0=192.0.2.1"]))
        #expect(config?.hasUnannouncedIPv6 == true)
        #expect(try FRRConfig(site: site(), host: host(["eth0=192.0.2.1"]))?.hasUnannouncedIPv6 == false)
    }

    @Test("FRR's version comes from its running config")
    func versions() {
        func parse(_ line: String) -> FRRVersion? {
            FRRVersion(runningConfig: "Building configuration...\n\nCurrent configuration:\n!\n\(line)\nfrr defaults\n")
        }
        #expect(parse("frr version 10.5.1") == FRRVersion(major: 10, minor: 5))
        #expect(parse("frr version 10.6-dev") == FRRVersion(major: 10, minor: 6))
        #expect(parse("hostname frr") == nil)
        #expect(FRRVersion(major: 8, minor: 4) < .minimum)
    }

    @Test("A file is Strato's, untouched, or the operator's")
    func ownership() throws {
        let ours = try render(site(), host()).joined(separator: "\n")
        #expect(FRRConfigFile.isManaged(ours))
        // What FRR's `write` command leaves: no comments, its own order.
        #expect(FRRConfigFile.isManaged("frr version 10.5.1\n!\nroute-map STRATO-OUT4 permit 10\nexit\n"))
        let package = "# default to using syslog.\n#\nlog syslog informational\n"
        #expect(!FRRConfigFile.isManaged(package) && FRRConfigFile.isUntouched(package))
        let operators = "log syslog informational\nrouter bgp 65000\n neighbor 192.0.2.1 remote-as 65001\n"
        #expect(!FRRConfigFile.isManaged(operators) && !FRRConfigFile.isUntouched(operators))
    }

    @Test("Interfaces that FRR has and the config doesn't get an empty section")
    func droppedInterfaces() {
        let running = "interface eth0\n ipv6 nd ra-interval 10\nexit\n!\ninterface eth1\nexit\n!\ninterface lo\nexit\n"
        #expect(
            FRRConfigFile.reloadable("interface lo\nexit\ninterface eth0\nexit\n", running: running)
                == "interface lo\nexit\ninterface eth0\nexit\ninterface eth1\nexit\n")
    }
}
