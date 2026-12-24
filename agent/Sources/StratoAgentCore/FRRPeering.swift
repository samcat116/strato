import Foundation
import StratoShared

/// How FRR on one host of a peered site exchanges routes with the site's other
/// hosts, and takes part in their shared address (STR-447, ADR 0017).
public struct FRRPeering: Sendable, Equatable {
    public struct Neighbor: Sendable, Equatable {
        public let address: IPv4Address
        public let isRouteReflector: Bool
    }

    /// Up to this many hosts, each has a session with every other one, so routes
    /// don't depend on the reflectors. In a larger site only the reflectors do.
    static let maxMeshedHosts = 8

    /// The network card on the network that the hosts share.
    public let interface: String
    public let address: IPv4Address
    public let isRouteReflector: Bool
    public let neighbors: [Neighbor]
    public let shared: SharedUplinkAddress
    /// Another one on each host, up to 253 of them. Between two hosts with the
    /// same priority the source address decides. For IPv6 FRR sends from the
    /// virtual MAC's address, which all hosts have, so none of them would ever
    /// give the shared address up again.
    let priority: Int
    let secret: String

    init(site: DesiredSiteUplink, agentID: String, addresses: [HostRouting.Address]) throws(FRRConfigError) {
        guard let shared = SharedUplinkAddress(site: site) else { throw .notAPeer(site.sharedAddress) }
        guard let secret = site.optionalPeerSecret, !secret.isEmpty else { throw .missingPeerSecret }
        let own = site.hosts.values.first { $0.agentID.lowercased() == agentID.lowercased() }
        guard let own, let address = own.optionalAddress.flatMap(IPv4Address.init) else {
            throw .notAPeer(shared.address.description)
        }
        guard let device = addresses.first(where: { $0.ip == address.description })?.device else {
            throw .missingPeerAddress(address.description)
        }
        self.interface = device
        self.address = address
        self.isRouteReflector = own.isRouteReflector
        self.shared = shared
        self.secret = secret
        let others = site.hosts.values.compactMap { host -> Neighbor? in
            guard host != own, let address = host.optionalAddress.flatMap(IPv4Address.init) else { return nil }
            return Neighbor(address: address, isRouteReflector: host.isRouteReflector)
        }
        priority = max(1, 254 - others.count { $0.address.raw < address.raw })
        let isMeshed = others.count < Self.maxMeshedHosts || !others.contains(where: \.isRouteReflector)
        neighbors = others.filter { isMeshed || own.isRouteReflector || $0.isRouteReflector }
            .sorted { $0.address.raw < $1.address.raw }
    }
}

extension FRRConfigRenderer {
    static func render(_ config: FRRConfig, _ peering: FRRPeering) -> String {
        let shared = peering.shared
        let vrrp = " vrrp \(shared.routerID)"
        var lines = preamble
        lines += ["interface \(peering.interface)", "\(vrrp) version 3", "\(vrrp) priority \(peering.priority)"]
        // A host that comes back would otherwise take the address before it has
        // learned the other hosts' routes.
        lines += [" no vrrp \(shared.routerID) preempt", "\(vrrp) advertisement-interval 500"]
        lines.append("\(vrrp) ip \(shared.address)")
        if let address6 = shared.address6 { lines.append("\(vrrp) ipv6 \(address6)") }
        lines += ["exit", "!"]

        lines += filters(config, loopback: nil, loopback6: nil)
        lines += [
            "router bgp \(config.asNumber)", " bgp router-id \(peering.address)", " no bgp default ipv4-unicast",
        ]
        for neighbor in peering.neighbors {
            lines += [
                " neighbor \(neighbor.address) remote-as internal",
                " neighbor \(neighbor.address) password \(peering.secret)",
            ]
            lines += timing(neighbor.address.description)
        }
        // IPv6 routes use the same sessions. Both families are always on, because
        // turning one on later resets every session.
        for (family, filter) in [("ipv4", filter), ("ipv6", filter6)] {
            lines += [
                " !", " address-family \(family) unicast", "  redistribute table-direct \(AdvertiserRouter.routeTable)",
            ]
            for neighbor in peering.neighbors {
                lines.append("  neighbor \(neighbor.address) activate")
                // Also in a site that is small enough to do without. Then its
                // sessions stay up while it grows.
                if peering.isRouteReflector, !neighbor.isRouteReflector {
                    lines.append("  neighbor \(neighbor.address) route-reflector-client")
                }
                lines += [
                    "  neighbor \(neighbor.address) next-hop-self",
                    "  neighbor \(neighbor.address) route-map \(filter) out",
                ]
            }
            lines.append(" exit-address-family")
        }
        lines += ["exit", "!"]
        return lines.joined(separator: "\n") + "\n"
    }
}
