import StratoShared
import Testing

@testable import StratoAgentCore

/// STR-441: rules that keep the host from forwarding its VMs' traffic. The ones
/// of Docker 29, ufw and firewalld are as `nft` 1.1.6 prints them, without the
/// chains that forwarded packets don't get to.
@Suite("Forward firewall")
struct ForwardFirewallTests {
    private let uplink = RoutedHostUplink(
        gateway: IPv4CIDR("203.0.113.1/24")!, gateway6: IPv6CIDR("2001:db8::1/64")!,
        pools: [IPv4CIDR("203.0.113.0/24")!])

    private struct Rule {
        let chain: String
        let handle: Int
        let expression: String

        init(_ chain: String, _ handle: Int, _ expression: String) {
            self.chain = chain
            self.handle = handle
            self.expression = expression
        }
    }

    private static func input(_ name: String) -> String { device("iifname", name) }
    private static func output(_ name: String) -> String { device("oifname", name) }
    private static func device(_ key: String, _ name: String, _ op: String = "==") -> String {
        #"{"match":{"op":"\#(op)","left":{"meta":{"key":"\#(key)"}},"right":"\#(name)"}}"#
    }
    private static func jump(_ chain: String) -> String { #"{"jump":{"target":"\#(chain)"}}"# }
    private static let conntrack = #"{"xt":{"type":"match","name":"conntrack"}}"#
    private static let accept = #"{"accept":null}"#
    private static let drop = #"{"drop":null}"#
    private static let counter = #"{"counter":{"packets":0,"bytes":0}}"#

    /// A table whose first chain has the forward hook.
    private func table(
        _ family: String = "ip", _ name: String = "filter", policy: String = "drop", hook: String, chains: [String],
        _ rules: [Rule]
    ) -> String {
        let hookChain =
            #"{"chain":{"family":"\#(family)","table":"\#(name)","name":"\#(hook)","handle":1,"type":"filter","#
            + #""hook":"forward","prio":0,"policy":"\#(policy)"}}"#
        let others = chains.map { #"{"chain":{"family":"\#(family)","table":"\#(name)","name":"\#($0)","handle":2}}"# }
        let rows = rules.map {
            #"{"rule":{"family":"\#(family)","table":"\#(name)","chain":"\#($0.chain)","handle":\#($0.handle),"#
                + #""expr":[\#($0.expression)]}}"#
        }
        return #"{"nftables":[{"metainfo":{"json_schema_version":1}},"#
            + ([hookChain] + others + rows).joined(separator: ",") + "]}"
    }

    private func problem(_ json: String, listing: String? = nil) throws -> String? {
        let firewall = try ForwardFirewall(json: [json], listings: listing.map { [$0] } ?? [])
        return uplink.firewallProblem(firewall, bridge: "br-ex", links: ["eth0"])
    }

    private func docker(user: [Rule] = []) -> String {
        table(
            hook: "FORWARD",
            chains: [
                "DOCKER", "DOCKER-FORWARD", "DOCKER-BRIDGE", "DOCKER-CT", "DOCKER-INTERNAL", "DOCKER-USER",
            ],
            [
                Rule(
                    "DOCKER", 14,
                    [Self.device("iifname", "docker0", "!="), Self.output("docker0"), Self.drop].joined(separator: ",")),
                Rule("DOCKER-FORWARD", 10, [Self.counter, Self.jump("DOCKER-CT")].joined(separator: ",")),
                Rule("DOCKER-FORWARD", 9, Self.jump("DOCKER-INTERNAL")),
                Rule("DOCKER-FORWARD", 8, Self.jump("DOCKER-BRIDGE")),
                Rule("DOCKER-FORWARD", 13, [Self.input("docker0"), Self.accept].joined(separator: ",")),
                Rule("DOCKER-BRIDGE", 16, [Self.output("docker0"), Self.jump("DOCKER")].joined(separator: ",")),
                Rule("DOCKER-CT", 15, [Self.output("docker0"), Self.conntrack, Self.accept].joined(separator: ",")),
                Rule("FORWARD", 12, Self.jump("DOCKER-USER")),
                Rule("FORWARD", 7, Self.jump("DOCKER-FORWARD")),
            ] + user)
    }

    @Test("Docker's rules are reported until its chain for the operator allows the bridge")
    func dockerRules() throws {
        let problem = try #require(try problem(docker()))
        #expect(problem.contains("br-ex to eth0") && problem.contains("DOCKER-USER"))

        let out = Rule("DOCKER-USER", 17, [Self.input("br-ex"), Self.accept].joined(separator: ","))
        let back = Rule("DOCKER-USER", 18, [Self.output("br-ex"), Self.accept].joined(separator: ","))
        #expect(try self.problem(docker(user: [out]))?.contains("eth0 to br-ex") == true)
        #expect(try self.problem(docker(user: [out, back])) == nil)
    }

    private func ufw(user: [Rule] = []) -> String {
        let icmp =
            #"{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"protocol"}},"right":"icmp"}},"#
            + #"{"xt":{"type":"match","name":"icmp"}},"# + Self.accept
        return table(
            hook: "FORWARD",
            chains: ["ufw-before-forward", "ufw-after-logging-forward", "ufw-reject-forward", "ufw-user-forward"],
            [
                Rule("ufw-before-forward", 55, [Self.conntrack, Self.accept].joined(separator: ",")),
                Rule("ufw-before-forward", 62, icmp),
                Rule("ufw-before-forward", 95, Self.jump("ufw-user-forward")),
                Rule(
                    "ufw-after-logging-forward", 100,
                    #"{"limit":{"rate":3,"burst":10,"per":"minute"}},{"xt":{"type":"target","name":"LOG"}}"#),
                Rule("FORWARD", 35, Self.jump("ufw-before-forward")),
                Rule("FORWARD", 37, Self.jump("ufw-after-logging-forward")),
                Rule("FORWARD", 38, Self.jump("ufw-reject-forward")),
            ] + user)
    }

    private func ufwListing(state: String) -> String {
        """
        table ip filter { # handle 1
        \tchain ufw-before-forward { # handle 27
        \t\tct state \(state) counter packets 0 bytes 0 accept # handle 55
        \t}
        }
        """
    }

    @Test("ufw's rules are reported, which takes the listing to know its connection states")
    func ufwRules() throws {
        #expect(ForwardFirewall.needsListing(json: ufw()))
        #expect(!ForwardFirewall.needsListing(json: table(hook: "FORWARD", chains: [], [])))
        let listing = ufwListing(state: "related,established")
        let problem = try #require(try problem(ufw(), listing: listing))
        #expect(problem.contains("the table ip filter") && !problem.contains("Docker"))

        // Without it, or with one that also lets new connections in, it is not certain.
        #expect(try self.problem(ufw()) == nil)
        #expect(try self.problem(ufw(), listing: ufwListing(state: "new,established")) == nil)
        #expect(try self.problem(ufw(), listing: ufwListing(state: "!= invalid")) == nil)

        let allowed = [
            Rule("ufw-user-forward", 108, [Self.input("br-ex"), Self.accept].joined(separator: ",")),
            Rule("ufw-user-forward", 112, [Self.output("br-ex"), Self.accept].joined(separator: ",")),
        ]
        #expect(try self.problem(ufw(user: allowed), listing: listing) == nil)
    }

    private func firewalld(policies: [Rule]) -> String {
        func state(_ op: String, _ key: String, _ value: String) -> String {
            #"{"match":{"op":"\#(op)","left":{"ct":{"key":"\#(key)"}},"right":\#(value)}}"#
        }
        let special =
            #"{"match":{"op":"==","left":{"payload":{"protocol":"ip6","field":"daddr"}},"right":{"set":["#
            + #"{"prefix":{"addr":"::ffff:0.0.0.0","len":96}},{"prefix":{"addr":"2002:a00::","len":24}}]}}}"#
        let reject = #"{"reject":{"type":"icmpx","expr":"admin-prohibited"}}"#
        return table(
            "inet", "firewalld", policy: "accept", hook: "filter_FORWARD",
            chains: ["filter_FORWARD_POLICIES", "filter_FWD_public", "filter_FWD_public_pre"],
            [
                Rule(
                    "filter_FORWARD", 26,
                    [state("==", "state", #"{"set":["established","related"]}"#), Self.accept].joined(separator: ",")),
                Rule("filter_FORWARD", 27, [state("in", "status", #""dnat""#), Self.accept].joined(separator: ",")),
                Rule("filter_FORWARD", 28, [Self.input("lo"), Self.accept].joined(separator: ",")),
                Rule("filter_FORWARD", 29, [state("in", "state", #""invalid""#), Self.drop].joined(separator: ",")),
                Rule("filter_FORWARD", 45, [special, reject].joined(separator: ",")),
                Rule("filter_FORWARD", 31, Self.jump("filter_FORWARD_POLICIES")),
                Rule("filter_FORWARD", 32, reject),
                Rule("filter_FWD_public", 94, Self.jump("filter_FWD_public_pre")),
            ] + policies + [Rule("filter_FORWARD_POLICIES", 130, reject)])
    }

    @Test("firewalld's rules are reported, though its chain accepts by default")
    func firewalldRules() throws {
        let zone = Rule("filter_FORWARD_POLICIES", 137, Self.jump("filter_FWD_public"))
        #expect(try problem(firewalld(policies: [zone]))?.contains("the table inet firewalld") == true)
        let allowed = Rule("filter_FORWARD_POLICIES", 138, Self.accept)
        #expect(try problem(firewalld(policies: [zone, allowed])) == nil)
    }

    @Test("Rules that only may apply are not reported")
    func uncertainRules() throws {
        for expression in [
            #"{"match":{"op":"==","left":{"meta":{"key":"mark"}},"right":7}},{"accept":null}"#,
            #"{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":"@allowed"}},{"accept":null}"#,
            #"{"xt":{"type":"match","name":"set"}},{"accept":null}"#,
            #"{"xt":{"type":"target","name":"NFQUEUE"}}"#,
            #"{"vmap":{"key":{"meta":{"key":"iifname"}},"data":{"set":[]}}}"#,
            #"{"jump":{"target":"missing"}}"#,
        ] {
            #expect(
                try problem(table(hook: "f", chains: [], [Rule("f", 3, expression)])) == nil, "\(expression)")
        }
        // This one lets most packets through.
        let limited = Rule("f", 3, #"{"limit":{"rate":1,"per":"second"}},{"drop":null}"#)
        #expect(try problem(table("inet", policy: "accept", hook: "f", chains: [], [limited])) == nil)
    }

    @Test("Sets, ranges and negations are followed")
    func matches() throws {
        func rules(_ right: String, op: String = "==") -> String {
            let source = #"{"payload":{"protocol":"ip","field":"saddr"}}"#
            return table(
                policy: "accept", hook: "f", chains: [],
                [Rule("f", 3, #"{"match":{"op":"\#(op)","left":\#(source),"right":\#(right)}},{"drop":null}"#)])
        }
        let range = #"{"prefix":{"addr":"203.0.113.0","len":24}}"#
        #expect(try problem(rules(range)) != nil)
        #expect(try problem(rules(#"{"set":["192.0.2.1",\#(range)]}"#)) != nil)
        #expect(try problem(rules(range, op: "!=")) == nil)
        #expect(try problem(rules(#"{"prefix":{"addr":"10.0.0.0","len":8}}"#)) == nil)
        let wildcard = Rule("f", 3, [Self.input("br-*"), Self.drop].joined(separator: ","))
        #expect(try problem(table(policy: "accept", hook: "f", chains: [], [wildcard])) != nil)
    }

    @Test("Only tables with a forward chain are read, and the agent's own isn't")
    func tables() throws {
        let ours = table("inet", ForwardFirewall.ownTable, hook: "forward", chains: [], [])
        #expect(try ForwardFirewall(json: [ours]).forwardTables.isEmpty)
        #expect(try problem(ours) == nil)
        let both = try ForwardFirewall(json: [docker(), firewalld(policies: [])])
        #expect(both.forwardTables.map(\.name) == ["firewalld", "filter"])
        #expect(try ForwardFirewall(json: [#"{"nftables":[]}"#]).forwardTables.isEmpty)
    }

    @Test("Rules for one family don't touch the other")
    func families() throws {
        let ipv6 = try #require(try problem(table("ip6", hook: "FORWARD", chains: [], [])))
        #expect(ipv6.contains("ip6 filter"))
        let ipv4Only = RoutedHostUplink(gateway: IPv4CIDR("203.0.113.1/24")!)
        let firewall = try ForwardFirewall(json: [table("ip6", hook: "FORWARD", chains: [], [])])
        #expect(ipv4Only.firewallProblem(firewall, bridge: "br-ex", links: ["eth0"]) == nil)
    }
}
