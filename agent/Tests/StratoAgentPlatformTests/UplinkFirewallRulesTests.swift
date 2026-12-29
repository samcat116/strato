import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Uplink firewall rules")
struct UplinkFirewallRulesTests {
    static func rules(
        gateway6: String? = "2001:db8:1::1/64", pools6: [String] = ["2001:db8:1::/64"], links: [String] = ["eth0"]
    ) throws -> UplinkFirewallRules {
        UplinkFirewallRules(
            bridge: "br-ex",
            uplink: RoutedHostUplink(
                gateway: try #require(IPv4CIDR("203.0.113.1/24")), gateway6: gateway6.flatMap(IPv6CIDR.init),
                pools: try ["203.0.113.0/24", "198.51.100.7/25"].map { try #require(IPv4CIDR($0)) },
                pools6: try pools6.map { try #require(IPv6CIDR($0)) }),
            links: links)
    }

    @Test("Only the gateway answers VMs, and only to ping")
    func toHost() throws {
        let lines = try Self.rules().script.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let start = try #require(lines.firstIndex(of: "chain vm_to_host {"))
        #expect(
            lines[start...].prefix { $0 != "}" }.dropFirst() == [
                "ct state { established, related } ct direction reply accept",
                "iifname \"br-ex\" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept",
                "ip daddr 203.0.113.1 icmp type echo-request accept",
                "ip6 daddr 2001:db8:1::1 icmpv6 type echo-request accept",
                "counter drop comment \"VM to host\"",
            ])
    }

    @Test("Pools are written as ranges, and a site without IPv6 keeps its rules for that")
    func pools() throws {
        let both = try Self.rules().script
        #expect(both.contains("elements = { 198.51.100.0/25, 203.0.113.0/24 }"))
        #expect(both.contains("elements = { 2001:db8:1::/64 }"))
        let v4 = try Self.rules(gateway6: nil, pools6: []).script
        #expect(!v4.contains("2001:db8"))
        // Nothing is in the set, so every IPv6 source from the bridge is dropped.
        #expect(v4.contains("ip6 saddr @pools6 accept"))
    }

    @Test("VMs may leave through the uplinks and the bridge")
    func links() throws {
        let script = try Self.rules(links: ["eth0", "eth1"]).script
        #expect(script.contains("oifname { \"br-ex\", \"eth0\", \"eth1\" } accept"))
        #expect(try Self.rules(links: []).script.contains("oifname { \"br-ex\" } accept"))
    }

    @Test("nft accepts the rules", .enabled(if: canRunNFT), arguments: [true, false])
    func syntax(hasIPv6: Bool) async throws {
        let rules = try hasIPv6 ? Self.rules() : Self.rules(gateway6: nil, pools6: [])
        try await Self.check(rules.script)
    }

    static func check(_ script: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).nft")
        defer { try? FileManager.default.removeItem(at: file) }
        try script.write(to: file, atomically: true, encoding: .utf8)
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/sbin/nft"), arguments: ["--check", "-f", file.path])
        #expect(result.terminationStatus == 0, "\(result.combinedOutput)")
    }

    /// `nft` asks the kernel even for a check, which only root may do.
    static let canRunNFT = geteuid() == 0 && FileManager.default.isExecutableFile(atPath: "/usr/sbin/nft")
}
