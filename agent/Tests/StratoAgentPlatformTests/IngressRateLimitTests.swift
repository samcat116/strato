import Testing

@testable import StratoAgentCore

/// The cap on what guests may send to the agent's own service ports.
@Suite("Ingress rate limit")
struct IngressRateLimitTests {
    @Test("The burst floor keeps a very low rate from dropping every other packet")
    func burstHasAFloor() throws {
        // A quarter-second of headroom, floored at 32: a query and its retry
        // should not be the thing that trips the limiter.
        for (rate, burst) in [(4, "32"), (1024, "256")] {
            let limit = try #require(IngressRateLimit(device: "rsv0", ratePPS: rate, tcBinaryPath: "/sbin/tc"))
            let arguments = try #require(limit.commands.last).arguments
            let index = try #require(arguments.firstIndex(of: "pkts_burst"))
            #expect(arguments[index + 1] == burst)
        }
    }

    @Test("Only a discipline that is already there is harmless")
    func toleratesItsOwnSuccess() throws {
        // Any other failure means there is no limit, which has to be tried
        // again and then reported rather than swallowed.
        let limit = try #require(IngressRateLimit(device: "rsv0", ratePPS: 1024, tcBinaryPath: "/sbin/tc"))
        #expect(limit.commands[0].tolerates("RTNETLINK answers: File exists"))
        #expect(limit.commands[0].tolerates("Error: Exclusivity flag on, cannot modify."))
        #expect(!limit.commands[0].tolerates("Cannot find device \"rsv0\""))
        #expect(!limit.commands[1].tolerates("Error: Parent Qdisc doesn't exists."))
    }

    @Test("Connections to the S3 gateway pass before the limit")
    func leavesOutAPort() throws {
        let limit = try #require(
            IngressRateLimit(
                device: "rsv0", ratePPS: 1024, unlimitedTCPPort: 443, startingOver: true, tcBinaryPath: "/sbin/tc"))
        #expect(
            limit.commands.map { $0.arguments.prefix(2).joined(separator: " ") } == [
                "qdisc del", "qdisc add", "filter add", "filter replace",
            ])
        #expect(limit.commands[0].tolerates("Error: Invalid handle."))
        #expect(
            limit.commands[2].arguments.suffix(9)
                == [
                    "1", "protocol", "ip", "flower", "ip_proto", "tcp", "dst_port", "443", "action", "pass",
                ].suffix(9))
        let arguments = limit.commands[3].arguments
        #expect(arguments[try #require(arguments.firstIndex(of: "prio")) + 1] == "2")
    }

    @Test("A device counts as limited while its ingress discipline is there")
    func readsLimitedDevices() throws {
        // From iproute2 6.1, with one resolver port that Open vSwitch stripped.
        let json = """
            [{"kind":"noqueue","handle":"0:","dev":"lo","root":true,"refcnt":2,"options":{}},\
            {"kind":"noqueue","handle":"0:","dev":"rsv000000000001","root":true,"refcnt":2,"options":{}},\
            {"kind":"ingress","handle":"ffff:","dev":"rsv000000000001","parent":"ffff:fff1","options":{}},\
            {"kind":"noqueue","handle":"0:","dev":"rsv000000000002","root":true,"refcnt":2,"options":{}}]
            """
        #expect(try IngressRateLimit.limitedDevices(json) == ["rsv000000000001"])
        #expect(try IngressRateLimit.limitedDevices("\n") == [])
        #expect(throws: (any Error).self) { try IngressRateLimit.limitedDevices("Option \"-j\" is unknown") }
    }
}
