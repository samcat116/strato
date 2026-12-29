import Foundation
import Testing

@testable import StratoAgentCore

@Suite("Resolver firewall rules")
struct ResolverFirewallRulesTests {
    @Test("Guests reach the resolver on this host, and nothing else")
    func toHost() throws {
        let lines = ResolverFirewallRules.script.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let start = try #require(lines.firstIndex(of: "chain to_host {"))
        #expect(
            lines[start...].prefix { $0 != "}" }.dropFirst() == [
                "type filter hook input priority filter - 10; policy accept;",
                "iifname != \"rsv*\" accept",
                "meta l4proto { tcp, udp } th dport 53 accept",
                "ct state { established, related } accept",
                "icmp type echo-request accept",
                "icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert } accept",
                "counter drop comment \"guest to host\"",
            ])
    }

    @Test("nft accepts the rules", .enabled(if: UplinkFirewallRulesTests.canRunNFT))
    func syntax() async throws {
        try await UplinkFirewallRulesTests.check(ResolverFirewallRules.script)
    }
}
