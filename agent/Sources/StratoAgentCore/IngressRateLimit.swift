import Foundation

/// The cap on how many packets per second guests may send to one of the agent's
/// own service ports: the DNS resolver's or instance metadata's.
///
/// Kept apart from a port's setup because the two fail differently. Setup rolls
/// the port back when one of its commands fails. A missing limit must never do
/// that: an unlimited resolver beats no resolver.
public struct IngressRateLimit: Sendable, Equatable {
    /// Run in order. They can run again at any time.
    public let commands: [NetnsCommand]

    /// Nil when `ratePPS` is zero, which means no limit. `namespace` is the one
    /// that holds `device`, or nil for the host's own. Connections to
    /// `unlimitedTCPPort` don't count. `startingOver` removes what is there first,
    /// which it takes to go from a port to another one or to none.
    public init?(
        device: String, namespace: String? = nil, ratePPS: Int, unlimitedTCPPort: Int? = nil,
        startingOver: Bool = false, tcBinaryPath: String
    ) {
        guard ratePPS > 0 else { return nil }
        let scope = namespace.map { ["-n", $0] } ?? []
        let reset = NetnsCommand(
            tcBinaryPath, scope + ["qdisc", "del", "dev", device, "ingress"],
            tolerated: ["Invalid handle", "Cannot find specified qdisc", "No such file or directory"])
        let pass = unlimitedTCPPort.map {
            NetnsCommand(
                tcBinaryPath,
                scope + [
                    "filter", "add", "dev", device, "parent", "ffff:", "prio", "1", "protocol", "ip",
                    "flower", "ip_proto", "tcp", "dst_port", String($0), "action", "pass",
                ])
        }
        let limit = [
            // Two texts for "it is already there": the newer comes from the kernel.
            NetnsCommand(
                tcBinaryPath, scope + ["qdisc", "add", "dev", device, "handle", "ffff:", "ingress"],
                tolerated: ["File exists", "Exclusivity flag on"]),
            // `replace` with an explicit handle rather than `add`, which would
            // stack a second policer on every run and so halve the rate.
            NetnsCommand(
                tcBinaryPath,
                scope + [
                    "filter", "replace", "dev", device, "parent", "ffff:",
                    "handle", "0x1", "prio", pass == nil ? "1" : "2", "protocol", "all", "matchall",
                    "action", "police",
                    "pkts_rate", String(ratePPS),
                    // A quarter-second of headroom, floored so a very low
                    // configured rate still admits a burst of one query and
                    // its retry rather than dropping every other packet.
                    "pkts_burst", String(max(ratePPS / 4, 32)),
                    "conform-exceed", "drop",
                ]),
        ]
        commands = (startingOver ? [reset] : []) + [limit[0]] + (pass.map { [$0] } ?? []) + [limit[1]]
    }

    private struct QdiscJSON: Decodable {
        let kind: String?
        let dev: String?
    }

    /// `tc` arguments that list the queueing disciplines of every device in the
    /// host's namespace.
    public static let query = ["-j", "qdisc", "show"]

    /// The devices that still have the discipline a limit hangs off, from the
    /// output of `query`.
    ///
    /// Open vSwitch takes it away. It sets up policing on its own ports as well,
    /// and for a port without any that means deleting the ingress discipline,
    /// whoever added it. It does so whenever it reconfigures its bridges after
    /// the port's link changed, and when `ovs-vswitchd` restarts (STR-581).
    public static func limitedDevices(_ json: String) throws -> Set<String> {
        guard !json.allSatisfy(\.isWhitespace) else { return [] }
        let rows = try JSONDecoder().decode([QdiscJSON].self, from: Data(json.utf8))
        return Set(rows.filter { $0.kind == "ingress" }.compactMap(\.dev))
    }
}
