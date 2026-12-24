import Foundation
import StratoShared

/// Finds rules on this host that drop the packets its kernel forwards for VMs at
/// a routed site (STR-441), such as the ones Docker, ufw and firewalld add.
///
/// It walks the forward chains with a made-up new connection. A rule with a
/// condition it doesn't know may let the connection through, so such a chain
/// is not reported: a missing report is better than a false one.
public struct ForwardFirewall: Sendable {
    /// The first packet of a TCP connection.
    public struct Packet: Sendable, Equatable {
        public let input: String
        public let output: String
        public let source: String?
        public let destination: String?
        public let isIPv6: Bool

        public init(input: String, output: String, source: String? = nil, destination: String? = nil, isIPv6: Bool) {
            self.input = input
            self.output = output
            self.source = source
            self.destination = destination
            self.isIPv6 = isIPv6
        }
    }

    /// A table with a chain that sees forwarded packets.
    public struct Table: Sendable, Hashable, Comparable {
        public let family: String
        public let name: String

        public static func < (a: Self, b: Self) -> Bool { (a.family, a.name) < (b.family, b.name) }
    }

    private struct Rule {
        let parts: [JSONValue]
        /// The connection states that a `conntrack` match of iptables asks for.
        let states: Set<String>?
    }

    private struct Chain {
        let table: Table
        let name: String
        let isForwardHook: Bool
        let dropsByDefault: Bool
        var rules: [Rule] = []
    }

    /// The agent's own table, with the rules that keep VMs away from the hosts
    /// (STR-444).
    static let ownTable = UplinkFirewallRules.table

    private var chains: [Table: [String: Chain]] = [:]

    /// Whether a table in JSON has rules that `nft` can only show as text. The
    /// rules from iptables extensions, as Docker and ufw use them, are like that.
    public static func needsListing(json: String) -> Bool { json.contains("\"xt\"") }

    /// From the output of `nft -j list chains`, or of `nft -j list table` with
    /// the one of `nft -a list table` for the tables that need it.
    public init(json: [String], listings: [String] = []) throws {
        let states = listings.reduce(into: [Table: [Int: Set<String>]]()) { Self.readStates(in: $1, into: &$0) }
        for text in json {
            guard
                case .array(let entries)? = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["nftables"]
            else { continue }
            for entry in entries {
                if let chain = entry["chain"], let table = Self.table(of: chain), let name = chain["name"]?.stringValue
                {
                    chains[table, default: [:]][name] = Chain(
                        table: table, name: name,
                        isForwardHook: chain["hook"]?.stringValue == "forward"
                            && chain["type"]?.stringValue == "filter",
                        dropsByDefault: chain["policy"]?.stringValue == "drop")
                } else if let rule = entry["rule"], let table = Self.table(of: rule),
                    let name = rule["chain"]?.stringValue, case .array(let parts)? = rule["expr"]
                {
                    var handle: Int?
                    if case .int(let value)? = rule["handle"] { handle = Int(value) }
                    chains[table]?[name]?.rules.append(
                        Rule(parts: parts, states: handle.flatMap { states[table]?[$0] }))
                }
            }
        }
    }

    /// Reads the states of lines such as
    /// `ct state related,established counter packets 0 bytes 0 accept # handle 20`.
    private static func readStates(in listing: String, into states: inout [Table: [Int: Set<String>]]) {
        var table: Table?
        for line in listing.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count > 3, words[0] == "table" {
                table = Table(family: String(words[1]), name: String(words[2]))
            }
            guard let table, words.count > 2, words[words.count - 2] == "handle",
                let handle = Int(words[words.count - 1]),
                let start = words.indices.first(where: { words[$0...].starts(with: ["ct", "state"]) }),
                start + 2 < words.count
            else { continue }
            let names = words[start + 2].split(separator: ",").map(String.init)
            // Anything else is a form that iptables rules don't have, such as `!=`.
            guard names.allSatisfy({ Self.connectionStates.contains($0) }) else { continue }
            states[table, default: [:]][handle] = Set(names)
        }
    }

    private static let connectionStates: Set = ["new", "established", "related", "invalid", "untracked"]

    private static func table(of entry: JSONValue) -> Table? {
        guard let family = entry["family"]?.stringValue, ["ip", "ip6", "inet"].contains(family),
            let name = entry["table"]?.stringValue, name != ownTable
        else { return nil }
        return Table(family: family, name: name)
    }

    /// The tables that have to be read in full.
    public var forwardTables: [Table] {
        chains.filter { $0.value.values.contains(where: \.isForwardHook) }.keys.sorted()
    }

    /// Whether Docker manages the rules. It has a chain for the operator's own.
    var hasDocker: Bool { chains.values.contains { $0["DOCKER-USER"] != nil } }

    /// The first chain that is certain to drop one of `packets`, and that packet.
    public func blocker(of packets: [Packet]) -> (chain: String, packet: Packet)? {
        for packet in packets {
            for table in forwardTables where table.family == "inet" || (table.family == "ip6") == packet.isIPv6 {
                for chain in chains[table, default: [:]].values.filter(\.isForwardHook).sorted(by: { $0.name < $1.name }
                ) {
                    let outcome = walk(chain, packet, depth: 0)
                    if outcome == .dropped || outcome == .end && chain.dropsByDefault {
                        return ("\(chain.name) of the table \(table.family) \(table.name)", packet)
                    }
                }
            }
        }
        return nil
    }

    private enum Outcome { case accepted, dropped, end, unknown }

    private func walk(_ chain: Chain, _ packet: Packet, depth: Int) -> Outcome {
        // The kernel's own limit on nested jumps.
        guard depth < 16 else { return .unknown }
        // A rule that may apply can only make the result less certain.
        var isCertain = true
        rules: for rule in chain.rules {
            var applies = true
            for part in rule.parts {
                guard case .object(let fields) = part, let (kind, value) = fields.first else { return .unknown }
                switch kind {
                case "match":
                    switch matches(value, packet) {
                    case true?: break
                    case false?: continue rules
                    case nil: applies = false
                    }
                case "counter", "log", "comment", "mangle", "notrack", "ct helper", "flow":
                    break
                case "accept":
                    if applies { return isCertain ? .accepted : .unknown }
                    isCertain = false
                case "drop", "reject":
                    if applies { return isCertain ? .dropped : .unknown }
                case "return":
                    if applies { return isCertain ? .end : .unknown }
                    isCertain = false
                case "jump", "goto":
                    guard let name = value["target"]?.stringValue, let target = chains[chain.table]?[name] else {
                        return .unknown
                    }
                    let outcome = walk(target, packet, depth: depth + 1)
                    switch outcome {
                    case .accepted, .dropped:
                        if applies { return isCertain ? outcome : .unknown }
                        if outcome == .accepted { isCertain = false }
                    case .end:
                        guard kind == "goto" else { continue rules }
                        if applies { return isCertain ? .end : .unknown }
                        isCertain = false
                    case .unknown:
                        isCertain = false
                    }
                case "xt":
                    switch Self.effect(ofExtension: value, states: rule.states) {
                    case .matches: break
                    case .differs: continue rules
                    case .drops:
                        if applies { return isCertain ? .dropped : .unknown }
                    case .unknown:
                        applies = false
                        if value["type"]?.stringValue != "match" { isCertain = false }
                    }
                case "limit", "quota", "connlimit", "ct count":
                    applies = false
                default:
                    // Verdict maps, queues and the like.
                    applies = false
                    isCertain = false
                }
            }
        }
        return isCertain ? .end : .unknown
    }

    private enum ExtensionEffect { case matches, differs, drops, unknown }

    /// What an extension of iptables does with a new TCP connection.
    private static func effect(ofExtension value: JSONValue, states: Set<String>?) -> ExtensionEffect {
        switch (value["type"]?.stringValue, value["name"]?.stringValue) {
        case ("match", "comment"), ("target", "LOG"), ("target", "NFLOG"), ("target", "TCPMSS"): .matches
        case ("match", "conntrack"), ("match", "state"):
            states.map { $0.contains("new") ? .matches : .differs } ?? .unknown
        // The last one is for IPv6 packets with a routing header.
        case ("match", "icmp"), ("match", "icmp6"), ("match", "udp"), ("match", "rt"): .differs
        case ("target", "REJECT"): .drops
        default: .unknown
        }
    }

    /// Nil when that can't be told.
    private func matches(_ match: JSONValue, _ packet: Packet) -> Bool? {
        guard let left = match["left"], let right = match["right"], let op = match["op"]?.stringValue,
            ["==", "!=", "in"].contains(op)
        else { return nil }
        var text: String?
        if let key = left["meta"]?["key"]?.stringValue {
            switch key {
            case "iifname", "iif": text = packet.input
            case "oifname", "oif": text = packet.output
            case "l4proto": text = "tcp"
            case "nfproto": text = packet.isIPv6 ? "ipv6" : "ipv4"
            default: return nil
            }
        } else if left["ct"]?["key"]?.stringValue == "state" {
            text = "new"
        } else if left["ct"]?["key"]?.stringValue == "status", ["dnat", "snat"].contains(right.stringValue) {
            // The host itself translates none of these addresses.
            return op == "!="
        } else if let payload = left["payload"], let field = payload["field"]?.stringValue,
            let header = payload["protocol"]?.stringValue
        {
            switch (header, field) {
            case ("ip", _) where packet.isIPv6, ("ip6", _) where !packet.isIPv6: return false
            case ("ip", "saddr"), ("ip6", "saddr"): text = packet.source
            case ("ip", "daddr"), ("ip6", "daddr"): text = packet.destination
            case ("ip", "protocol"), ("ip6", "nexthdr"): text = "tcp"
            case ("udp", _), ("icmp", _), ("icmpv6", _): return false
            default: return nil
            }
        }
        guard let text, let result = Self.contains(right, text) else { return nil }
        return op == "!=" ? !result : result
    }

    private static func contains(_ value: JSONValue, _ text: String) -> Bool? {
        switch value {
        case .string(let pattern):
            if pattern.hasPrefix("@") { return nil }
            if pattern.hasSuffix("*") { return text.hasPrefix(pattern.dropLast()) }
            if let a = IPv6Address(pattern), let b = IPv6Address(text) { return a == b }
            return pattern == text
        case .array(let values): return contains(any: values, text)
        case .object(let fields):
            if case .array(let values)? = fields["set"] { return contains(any: values, text) }
            guard let prefix = fields["prefix"], let base = prefix["addr"]?.stringValue,
                case .int(let length)? = prefix["len"]
            else { return nil }
            if let range = IPv4CIDR("\(base)/\(length)"), let address = IPv4Address(text) {
                return range.contains(address)
            }
            if let range = IPv6CIDR("\(base)/\(length)"), let address = IPv6Address(text) {
                return range.contains(address)
            }
            return nil
        default: return nil
        }
    }

    private static func contains(any values: [JSONValue], _ text: String) -> Bool? {
        let results = values.map { contains($0, text) }
        return results.contains(true) ? true : results.contains(nil) ? nil : false
    }
}

extension RoutedHostUplink {
    /// The connections that the host has to forward: out, in, and between two
    /// floating IPs.
    public func forwardedPackets(bridge: String, links: [String]) -> [ForwardFirewall.Packet] {
        func packets(_ address: String, isIPv6: Bool) -> [ForwardFirewall.Packet] {
            links.flatMap { link in
                [
                    .init(input: bridge, output: link, source: address, isIPv6: isIPv6),
                    .init(input: link, output: bridge, destination: address, isIPv6: isIPv6),
                ]
            } + [.init(input: bridge, output: bridge, source: address, destination: address, isIPv6: isIPv6)]
        }
        // Any address of the range will do. Rules are for ranges or devices.
        let v4 = packets(IPv4Address(raw: (pools.first ?? gateway).networkAddress.raw + 2).description, isIPv6: false)
        guard let gateway6 else { return v4 }
        let base = (pools6.first ?? gateway6).networkAddress
        return v4 + packets(IPv6Address(hi: base.hi, lo: base.lo | 2).description, isIPv6: true)
    }

    /// Why this host's firewall keeps outside traffic from its VMs.
    public func firewallProblem(_ firewall: ForwardFirewall, bridge: String, links: [String]) -> String? {
        guard let (chain, packet) = firewall.blocker(of: forwardedPackets(bridge: bridge, links: links)) else {
            return nil
        }
        return "This host's firewall drops traffic from \(packet.input) to \(packet.output), in the chain \(chain). "
            + "Allow forwarding to and from \(bridge)"
            + (firewall.hasDocker ? ", with rules in Docker's chain DOCKER-USER." : " in the firewall's settings.")
    }
}
