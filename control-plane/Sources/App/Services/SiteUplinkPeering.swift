import StratoShared
import Vapor

/// A site whose hosts exchange routes with each other, behind a router that only
/// takes static routes (STR-447, ADR 0017).
///
/// The hosts share an address on the network that they are all on. The router
/// sends everything for the site's address pools there, and the host that has
/// the address passes each packet on to the host that it is for. That works only
/// inside one subnet: a router between two hosts wouldn't know which of them has
/// a floating IP.
enum SiteUplinkPeering {
    /// Never leaves the site, so every site can use the same one.
    static let asNumber: UInt32 = 64512
    static let maxRouteReflectors = 2

    struct Host {
        let name: String
        /// With their prefixes, as the agent reported them. Nil before it has.
        let addresses: [String]?
    }

    /// The host's own address on the network that `shared` is on.
    static func address(of host: Host, near shared: IPv4Address) -> IPv4CIDR? {
        (host.addresses ?? []).compactMap(IPv4CIDR.init).first { $0.base != shared && $0.contains(shared) }
    }

    private static func address6(of host: Host, near shared: IPv6Address) -> IPv6CIDR? {
        (host.addresses ?? []).compactMap(IPv6CIDR.init).first { $0.base != shared && $0.contains(shared) }
    }

    /// Why hosts can't take part, one sentence for each such host.
    static func problems(hosts: [Host], shared: IPv4Address, shared6: IPv6Address?) -> [String] {
        // The hosts can disagree about the prefix. The first one that has an
        // address there stands for the network.
        let network = hosts.lazy.compactMap { address(of: $0, near: shared) }.first
        return hosts.compactMap { host in
            guard host.addresses != nil else {
                return "\(host.name) has not reported its addresses. Its agent is too old, or has not connected yet."
            }
            guard let own = address(of: host, near: shared) else {
                return "\(host.name) has no address in the subnet of the shared address \(shared). All hosts of a "
                    + "peered site must be in one subnet."
            }
            if let network, own.networkAddress != network.networkAddress || own.prefix != network.prefix {
                return "\(host.name) is in the subnet \(own.networkAddress)/\(own.prefix), and another host in "
                    + "\(network.networkAddress)/\(network.prefix). All hosts of a peered site must be in one subnet."
            }
            if let shared6, address6(of: host, near: shared6) == nil {
                return "\(host.name) has no IPv6 address in the subnet of the shared address \(shared6)."
            }
            return nil
        }
    }

    /// Refuses address ranges for VMs that the shared address is in, together with
    /// those that the site already has. For every change of a range or of the
    /// settings.
    static func assertOutside(_ pools: [String], site: Site) throws {
        guard site.uplinkType == .peered, let shared = site.uplinkSharedAddress.flatMap(IPv4Address.init) else {
            return
        }
        let shared6 = site.uplinkSharedAddress6.flatMap(IPv6Address.init)
        let ranges =
            pools + [site.uplinkGateway, site.uplinkGateway6, site.uplinkCIDR, site.uplinkCIDR6].compactMap { $0 }
        for range in ranges {
            // A host sends these ranges to its VMs. Its own network must be another.
            let isInside =
                IPv4CIDR(range)?.contains(shared) ?? shared6.flatMap { IPv6CIDR(range)?.contains($0) } ?? false
            guard !isInside else {
                throw Abort(
                    .conflict,
                    reason: "The shared address must be on the hosts' own network, and it is inside \(range), which "
                        + "belongs to the site's VMs")
            }
        }
    }

    /// Refuses settings that can't work with the site's current hosts.
    static func assertFits(_ site: Site, hosts: [Host]) throws {
        guard site.uplinkType == .peered, let shared = site.uplinkSharedAddress.flatMap(IPv4Address.init) else {
            return
        }
        let shared6 = site.uplinkSharedAddress6.flatMap(IPv6Address.init)
        // First, because such a host looks like one without an address of its own.
        for host in hosts {
            let own = (host.addresses ?? []).compactMap { $0.split(separator: "/").first }
            guard !own.contains(where: { $0 == shared.description || $0 == shared6?.description ?? "" }) else {
                throw Abort(.conflict, reason: "The shared address is already \(host.name)'s own address")
            }
        }
        let problems = problems(hosts: hosts, shared: shared, shared6: shared6)
        guard problems.isEmpty else { throw Abort(.conflict, reason: problems.joined(separator: " ")) }
        for host in hosts {
            if let network = address(of: host, near: shared),
                shared == network.networkAddress || shared.raw == network.networkAddress.raw | ~network.mask
            {
                throw Abort(
                    .conflict, reason: "\(shared) is not a host address in \(network.networkAddress)/\(network.prefix)")
            }
        }
    }

    /// What the operator adds to the router in front of the hosts.
    static func staticRoutes(
        to ranges: [String], shared: IPv4Address, shared6: IPv6Address?
    ) -> [SiteUplinkResponse.StaticRoute] {
        let v4 = ranges.compactMap(IPv4CIDR.init)
        let v6 = ranges.compactMap(IPv6CIDR.init)
        // A range inside another one, such as the uplink addresses inside a pool,
        // needs no route of its own.
        let routes4 = v4.filter { range in
            !v4.contains { $0 != range && $0.prefix <= range.prefix && $0.contains(range.base) }
        }
        let routes6 = v6.filter { range in
            !v6.contains { $0 != range && $0.prefix <= range.prefix && $0.contains(range.base) }
        }
        return routes4.map { .init(destination: "\($0.networkAddress)/\($0.prefix)", nextHop: shared.description) }
            + (shared6.map { shared6 in
                routes6.map { .init(destination: $0.description, nextHop: shared6.description) }
            } ?? [])
    }
}
