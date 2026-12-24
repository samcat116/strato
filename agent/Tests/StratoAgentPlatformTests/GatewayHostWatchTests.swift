import Testing

@testable import StratoAgentCore

@Suite("Gateway Host Watch")
struct GatewayHostWatchTests {
    typealias Reachability = GatewayHostWatch.Reachability

    /// What the watch says about host `b` after each `(second, is its tunnel up)`.
    private func timeline(_ observations: (Int, Bool)...) -> [Reachability] {
        var watch = GatewayHostWatch()
        let start = ContinuousClock.now
        return observations.map { second, isUp in
            let now = start + .seconds(second)
            watch.observe(hosts: ["b"], up: isUp ? ["b"] : [], at: now)
            return watch.reachability(of: "b", at: now)
        }
    }

    @Test("A lost tunnel counts at once, and a host that is back has to stay for a minute")
    func lostAndBack() {
        #expect(
            timeline((0, true), (1, true), (2, false), (3, true), (62, true), (63, true))
                == [.reachable, .reachable, .unreachable, .returning, .returning, .reachable])
        // It starts over when the tunnel goes down again.
        #expect(timeline((0, true), (1, false), (2, true), (60, false), (61, true), (70, true)).last == .returning)
    }

    /// OVN needs a moment to start BFD.
    @Test("A host that hasn't answered yet gets ten seconds")
    func firstAnswer() {
        #expect(timeline((0, false), (9, false), (10, false)) == [.unknown, .unknown, .unreachable])
        #expect(GatewayHostWatch().reachability(of: "b", at: .now) == .unknown)
    }

    @Test(
        "The first choice is the gateway while it answers, and nothing moves on a guess",
        arguments: [
            // The gateway, then the states of a and b, then the next gateway.
            ("a", .reachable, .reachable, "a"),
            ("a", .unreachable, .reachable, "b"),
            ("a", .unknown, .reachable, "a"),
            ("a", .returning, .reachable, "a"),
            ("b", .reachable, .reachable, "a"),
            ("b", .returning, .reachable, "b"),
            ("b", .unknown, .reachable, "b"),
            ("b", .returning, .unreachable, "a"),
            // Neither host is the network controller's, and that one is cut off.
            ("a", .unreachable, .unreachable, "a"),
            ("a", .unreachable, .unknown, "a"),
        ] as [(String, Reachability, Reachability, String)])
    func gateway(current: String, a: Reachability, b: Reachability, expected: String) {
        #expect(
            GatewayHostWatch.gateway(order: ["a", "b"], current: current) { $0 == "a" ? a : b } == expected)
    }

    @Test("A host has a tunnel when OVS says that one of its tunnels forwards")
    func parsing() throws {
        let output = """
            {"data":[["ovn-h2-0",["map",[["ovn-chassis-id","h2@10.255.0.2%10.255.0.1"]]]],["ovn-h2-1",["map",[["ovn-chassis-id","h2@10.255.1.2%10.255.0.1"]]]],["ovn-h3-0",["map",[["ovn-chassis-id","h3@10.255.0.3"]]]],["ovn-h22-0",["map",[["ovn-chassis-id","h22@10.255.0.4"]]]]],"headings":["name","external_ids"]}
            {"data":[["ovn-h2-0",["map",[["diagnostic","No Diagnostic"],["forwarding","false"],["state","down"]]]],["ovn-h2-1",["map",[["forwarding","true"],["state","up"]]]],["ovn-h3-0",["map",[["forwarding","false"],["state","down"]]]],["ovn-h22-0",["map",[]]]],"headings":["name","bfd_status"]}

            """
        #expect(try GatewayHostWatch.hostsWithTunnel(among: ["h2", "h3", "h22", "h4"], output: output) == ["h2"])
        let none = """
            {"data":[],"headings":["name","external_ids"]}
            {"data":[],"headings":["name","bfd_status"]}
            """
        #expect(try GatewayHostWatch.hostsWithTunnel(among: ["h2"], output: none) == [])
        #expect(throws: (any Error).self) {
            try GatewayHostWatch.hostsWithTunnel(among: ["h2"], output: "ovs-vsctl: no such file")
        }
    }
}
