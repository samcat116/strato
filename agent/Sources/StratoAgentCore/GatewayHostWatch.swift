import Foundation

/// Which of a site's gateway hosts answer, as seen from the network controller's
/// host.
///
/// With several `Gateway_Chassis` rows OVN fails over by itself, but not between
/// two hosts. A host that has lost its tunnels to all the others takes itself for
/// the isolated one and isn't the gateway, and with two hosts the survivor always
/// looks like that. So at such a site OVN gets one host, and the network
/// controller's agent names the other one when that host stops answering.
public struct GatewayHostWatch: Sendable {
    public enum Reachability: Sendable, Equatable {
        case reachable
        /// It answers again, but hasn't for long.
        case returning
        case unreachable
        /// Too early to tell.
        case unknown
    }

    /// How long a host has to answer again before it gets its gateways back.
    static let settlingTime = Duration.seconds(60)
    /// How long a host may take to answer for the first time.
    static let startupTime = Duration.seconds(10)

    private struct Tunnel {
        var isUp: Bool
        var since: ContinuousClock.Instant
        var hasChanged = false
    }
    private var tunnels: [String: Tunnel] = [:]

    public init() {}

    /// - Parameter up: The hosts with a tunnel that works. OVN removes the tunnel
    ///   to a host that shut down normally, so a missing one doesn't work either.
    public mutating func observe(hosts: Set<String>, up: Set<String>, at now: ContinuousClock.Instant) {
        tunnels = tunnels.filter { hosts.contains($0.key) }
        for host in hosts {
            let isUp = up.contains(host)
            guard let tunnel = tunnels[host] else {
                tunnels[host] = Tunnel(isUp: isUp, since: now)
                continue
            }
            if tunnel.isUp != isUp { tunnels[host] = Tunnel(isUp: isUp, since: now, hasChanged: true) }
        }
    }

    public func reachability(of host: String, at now: ContinuousClock.Instant) -> Reachability {
        guard let tunnel = tunnels[host] else { return .unknown }
        let age = now - tunnel.since
        if tunnel.isUp { return !tunnel.hasChanged || age >= Self.settlingTime ? .reachable : .returning }
        return tunnel.hasChanged || age >= Self.startupTime ? .unreachable : .unknown
    }

    /// The host that should be the gateway now.
    ///
    /// - Parameter order: The hosts it can be, first choice first.
    public static func gateway(
        order: [String], current: String, reachability: (String) -> Reachability
    ) -> String {
        guard let best = order.first(where: { reachability($0) == .reachable }) else {
            // Perhaps this host is the isolated one.
            guard reachability(current) == .unreachable else { return current }
            return order.first { reachability($0) == .returning } ?? current
        }
        guard reachability(current) != .unreachable, let rank = order.firstIndex(of: current) else { return best }
        return order.firstIndex(of: best)! < rank ? best : current
    }

    /// The hosts to which a tunnel works, from what `tunnelArguments` prints.
    public static func hostsWithTunnel(among hosts: Set<String>, output: String) throws -> Set<String> {
        let tables = try output.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
            try JSONDecoder().decode(Table.self, from: Data($0.utf8))
        }
        guard tables.count == 2 else { throw CocoaError(.coderReadCorrupt) }
        let up = Set(tables[1].rows.filter { $0.map["forwarding"] == "true" }.map(\.name))
        // `<chassis>@<address>`, and with several addresses on a host more after it.
        let ids = tables[0].rows.filter { up.contains($0.name) }.compactMap { $0.map["ovn-chassis-id"] }
        return hosts.filter { host in ids.contains { $0.hasPrefix("\(host)@") } }
    }

    /// For `ovs-vsctl`. `forwarding` is also what `ovn-controller` goes by.
    public static let tunnelArguments = [
        "--format=json", "--columns=name,external_ids", "find", "Port", "external_ids:ovn-chassis-id!=\"\"",
        "--", "--columns=name,bfd_status", "find", "Interface", "options:remote_ip!=\"\"",
    ]

    /// Two columns of an OVSDB table as JSON: a name and a map.
    private struct Table: Decodable {
        struct Row: Decodable {
            let name: String
            let map: [String: String]

            init(from decoder: any Decoder) throws {
                var row = try decoder.unkeyedContainer()
                name = try row.decode(String.self)
                var column = try row.nestedUnkeyedContainer()
                _ = try column.decode(String.self)
                map = Dictionary(
                    try column.decode([[String]].self).filter { $0.count == 2 }.map { ($0[0], $0[1]) },
                    uniquingKeysWith: { first, _ in first })
            }
        }
        let rows: [Row]

        private enum CodingKeys: String, CodingKey { case rows = "data" }
    }
}
