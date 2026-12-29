import Foundation
import Testing

@testable import StratoAgentCore

@Suite("Resolver firewall rules")
struct ResolverFirewallRulesTests {
    @Test("Guests reach the resolver on this host, and nothing else")
    func toHost() throws {
        let lines = ResolverFirewallRules.script.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func chain(_ name: String) throws -> [String] {
            let start = try #require(lines.firstIndex(of: "chain \(name) {"))
            return Array(lines[start...].prefix { $0 != "}" }.dropFirst())
        }
        #expect(
            try chain("to_host").filter { !$0.hasPrefix("#") } == [
                "type filter hook input priority filter - 10; policy accept;",
                "iifname \"rsv*\" meta iifkind \"openvswitch\" jump guest_to_host",
            ])
        #expect(
            try chain("guest_to_host") == [
                "meta l4proto { tcp, udp } th dport 53 accept",
                "ct state { established, related } ct direction reply accept",
                "icmp type echo-request accept",
                "icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert } accept",
                "counter drop comment \"guest to host\"",
            ])
    }

    @Test("An operator's interface isn't taken for a resolver's")
    func names() {
        #expect(isResolverHostInterfaceName(resolverHostInterfaceName(networkId: "net-1")))
        #expect(!isResolverHostInterfaceName("rsv0"))
        #expect(!isResolverHostInterfaceName("rsvp-uplink-net"))
        #expect(!isResolverHostInterfaceName(chassisServiceInterfaceName(networkId: "net-1")))
    }

    @Test("nft accepts the rules", .enabled(if: UplinkFirewallRulesTests.canRunNFT))
    func syntax() async throws {
        try await UplinkFirewallRulesTests.check(ResolverFirewallRules.script)
    }
}
