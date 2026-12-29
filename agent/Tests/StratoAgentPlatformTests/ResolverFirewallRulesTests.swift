import Foundation
import Testing

@testable import StratoAgentCore

@Suite("Resolver firewall rules")
struct ResolverFirewallRulesTests {
    @Test("Guests reach the resolver on this host, and nothing else")
    func toHost() throws {
        let lines = ResolverFirewallRules().script.split(separator: "\n")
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

    private static let withStorage = ResolverFirewallRules(objectStorage: [
        .init(interface: "rsv2", address: "169.254.1.2", port: 443),
        .init(interface: "rsv1", address: "169.254.1.1", port: 443),
    ])

    @Test("The S3 gateway's port leads to the proxy, which guests can't reach otherwise")
    func objectStorage() {
        let lines = Self.withStorage.script.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(
            lines.filter { $0.contains("18333") } == [
                "ct status dnat tcp dport 18333 accept",
                "iifname \"rsv1\" ip daddr 169.254.1.1 tcp dport 443 dnat ip to 169.254.1.1:18333",
                "iifname \"rsv2\" ip daddr 169.254.1.2 tcp dport 443 dnat ip to 169.254.1.2:18333",
            ])
        #expect(!ResolverFirewallRules().script.contains("nat"))
    }

    @Test(
        "nft accepts the rules", .enabled(if: UplinkFirewallRulesTests.canRunNFT),
        arguments: [ResolverFirewallRules(), withStorage])
    func syntax(rules: ResolverFirewallRules) async throws {
        try await UplinkFirewallRulesTests.check(rules.script)
    }

    @Test("An operator's interface isn't taken for a resolver's")
    func names() {
        #expect(isResolverHostInterfaceName(resolverHostInterfaceName(networkId: "net-1")))
        #expect(!isResolverHostInterfaceName("rsv0"))
        #expect(!isResolverHostInterfaceName("rsvp-uplink-net"))
        #expect(!isResolverHostInterfaceName(chassisServiceInterfaceName(networkId: "net-1")))
    }
}
