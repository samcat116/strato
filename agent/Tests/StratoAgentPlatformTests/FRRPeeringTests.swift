import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("FRR at a peered site")
struct FRRPeeringTests {
    private func id(_ host: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-0000000000\(9 + host)")! }

    /// Hosts 1 to `count`. The first two are route reflectors.
    private func site(
        hosts count: Int, without missing: Int? = nil, secret: String? = "s3cret", shared6: String? = "2001:db8:50::a"
    ) -> DesiredSiteUplink {
        DesiredSiteUplink(
            type: .peered, gatewayCIDR: "203.0.113.1/24", asNumber: 64512,
            addressPools: ["203.0.113.0/24", "2001:db8:113::/64"], gatewayHosts: [],
            hosts: (1...count).map { host in
                SiteUplinkHost(
                    agentId: id(host), name: "h\(host)", chassisName: nil,
                    address: host == missing ? nil : "192.168.50.1\(host)", isRouteReflector: host <= 2 ? true : nil)
            }, sharedAddress: "192.168.50.10", sharedAddress6: shared6, peerSecret: secret)
    }

    private func config(_ site: DesiredSiteUplink, on host: Int) throws -> FRRConfig {
        try #require(
            try FRRConfig(
                site: site, agentID: id(host).uuidString,
                addresses: [
                    .init(device: "eth1", cidr: "10.0.0.1/24"), .init(device: "eth0", cidr: "192.168.50.1\(host)/24"),
                ]))
    }

    private func neighbors(_ site: DesiredSiteUplink, of host: Int) throws -> [String] {
        try #require(try config(site, on: host).peering).neighbors.map(\.address.description)
    }

    @Test("A host's config has its sessions, the shared address and only single addresses to announce")
    func rendering() throws {
        let text = FRRConfigRenderer.render(
            try config(site(hosts: 3), on: 1), version: "10.5")
        let expected = """
            interface eth0
             vrrp 10 version 3
             vrrp 10 priority 254
             no vrrp 10 preempt
             vrrp 10 advertisement-interval 500
             vrrp 10 ip 192.168.50.10
             vrrp 10 ipv6 2001:db8:50::a
            exit
            """
        #expect(text.contains(expected))
        let bgp = """
            router bgp 64512
             bgp router-id 192.168.50.11
             no bgp default ipv4-unicast
             neighbor 192.168.50.12 remote-as internal
             neighbor 192.168.50.12 password s3cret
             neighbor 192.168.50.12 bfd
             neighbor 192.168.50.12 timers 3 9
             neighbor 192.168.50.12 timers connect 10
             neighbor 192.168.50.13 remote-as internal
             neighbor 192.168.50.13 password s3cret
             neighbor 192.168.50.13 bfd
             neighbor 192.168.50.13 timers 3 9
             neighbor 192.168.50.13 timers connect 10
             !
             address-family ipv4 unicast
              redistribute table-direct 4200
              neighbor 192.168.50.12 activate
              neighbor 192.168.50.12 next-hop-self
              neighbor 192.168.50.12 route-map STRATO-OUT4 out
              neighbor 192.168.50.13 activate
              neighbor 192.168.50.13 route-reflector-client
              neighbor 192.168.50.13 next-hop-self
              neighbor 192.168.50.13 route-map STRATO-OUT4 out
             exit-address-family
             !
             address-family ipv6 unicast
            """
        #expect(text.contains(bgp))
        #expect(text.contains("permit 203.0.113.0/24 ge 32\n"))
        #expect(text.contains("permit 2001:db8:113::/64 ge 128\n"))
        #expect(!text.contains("interface lo"))
        #expect(FRRConfigFile.isManaged(text))
    }

    @Test("Small sites have a session between every pair of hosts, larger ones only with the route reflectors")
    func sessions() throws {
        let small = site(hosts: 8)
        for host in 1...8 { #expect(try neighbors(small, of: host).count == 7) }
        let large = site(hosts: 9)
        #expect(try neighbors(large, of: 1).count == 8)
        #expect(try neighbors(large, of: 9) == ["192.168.50.11", "192.168.50.12"])

        // The reflectors' config doesn't change with the size, so their sessions
        // stay up while the other hosts drop theirs.
        let minimum = try #require(DependencyVersionPolicy.frr.minimum)
        let text = FRRConfigRenderer.render(try config(small, on: 1), version: minimum)
        #expect(text.contains("  neighbor 192.168.50.18 route-reflector-client\n"))
    }

    @Test("No two hosts have the same VRRP priority, whatever sessions they have")
    func priorities() throws {
        for count in [3, 20] {
            let priorities = try (1...min(count, 9)).map { host in
                try #require(try config(site(hosts: count), on: host).peering).priority
            }
            #expect(priorities == Array((0..<min(count, 9)).map { 254 - $0 }))
        }
    }

    @Test("A host without an address on the shared network is no peer")
    func hostElsewhere() throws {
        let site = site(hosts: 3, without: 3)
        #expect(try neighbors(site, of: 1) == ["192.168.50.12"])
        #expect(throws: FRRConfigError.notAPeer("192.168.50.10")) { try config(site, on: 3) }
        #expect(throws: FRRConfigError.missingPeerAddress("192.168.50.11")) {
            try FRRConfig(site: self.site(hosts: 3), agentID: id(1).uuidString, addresses: [])
        }
        #expect(throws: FRRConfigError.missingPeerSecret) { try config(self.site(hosts: 3, secret: nil), on: 1) }
    }

    @Test("Other site types get no sessions between hosts")
    func otherTypes() throws {
        var other = site(hosts: 3)
        for type in [SiteUplinkType.lan, .bgp] {
            other.uplinkType = type
            #expect(try FRRConfig(site: other, agentID: id(1).uuidString, addresses: []) == nil)
        }
        #expect(try FRRConfig(site: site(hosts: 3), host: nil) == nil)
    }

    @Test("Output that quotes the config doesn't show the password")
    func redaction() {
        let output = ProcessResult(
            terminationStatus: 1, standardOutput: Data(),
            standardError: Data("line 9: % Unknown command:  neighbor 192.168.50.12 password s3cret\nnext".utf8))
        let summary = FRRHost.summary(output)
        #expect(!summary.contains("s3cret") && summary.contains("line 9") && summary.contains("next"))
    }
}
