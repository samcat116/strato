import Foundation
import StratoShared

/// What FRR has to do on one host of a routed site (ADR 0017): announce the
/// addresses that live here.
///
/// At a BGP site it peers with the site's upstream routers (STR-435). The site
/// gives the AS number and the address pools, and the host gives its loopback
/// and its links. At a peered site it peers with the other hosts (STR-447), and
/// `peering` says how.
public struct FRRConfig: Sendable, Equatable {
    public let asNumber: UInt32
    public let loopback: IPv4Address
    public let loopback6: IPv6Address?
    public let links: [UplinkLink]
    public let pools: [IPv4CIDR]
    public let pools6: [IPv6CIDR]
    /// Nil at a BGP site. At a peered site there are no links, and `loopback` is
    /// the host's address among its peers, which only identifies it.
    public let peering: FRRPeering?
    /// The project networks to announce while OVN has them in their tables,
    /// which it does on the project's gateway host. Only at a BGP site.
    public let announced: [AnnouncedNetwork]

    /// Whether any session carries IPv6 routes. This doesn't depend on the site
    /// having IPv6 addresses: turning IPv6 on later would reset every session.
    var peersOverIPv6: Bool { peering != nil || links.contains(where: \.carriesIPv6) }

    /// The site or host has IPv6 addresses, and no link can announce them.
    public var hasUnannouncedIPv6: Bool { (loopback6 != nil || !pools6.isEmpty) && !peersOverIPv6 }

    /// Nil when FRR has nothing to do at this site. The networks in `refused`
    /// aren't announced, because this host can't route them.
    public init?(
        site: DesiredSiteUplink?, host: HostUplinkConfig?, refused: Set<UUID> = []
    ) throws(FRRConfigError) {
        guard let site, site.uplinkType == .bgp else { return nil }
        try self.init(
            asNumber: site.optionalAsNumber, addressPools: site.addressPools.values, host: host,
            announced: AnnouncedNetwork.list(from: site).filter { !refused.contains($0.networkID) })
    }

    /// Without address pools the host announces only its loopbacks, which is
    /// enough to reach the control plane and get the rest (STR-437).
    public init(
        asNumber: UInt32?, addressPools: [String] = [], host: HostUplinkConfig?, announced: [AnnouncedNetwork] = []
    ) throws(FRRConfigError) {
        guard let asNumber, asNumber != 0 else { throw .missingASNumber }
        guard let loopback = host?.loopback else { throw .missingLoopback }
        guard let links = host?.links, !links.isEmpty else { throw .missingLinks }
        guard links.contains(where: \.carriesIPv4) else { throw .noIPv4Neighbor }
        for link in links {
            if case .v6(let address) = link.neighbor, address.isLinkLocal { throw .linkLocalNeighbor(link.interface) }
        }
        let neighbors = links.compactMap(\.neighbor?.description)
        guard Set(neighbors).count == neighbors.count else { throw .repeatedNeighbor }

        self.asNumber = asNumber
        self.loopback = loopback
        self.loopback6 = host?.loopback6
        self.links = links
        (pools, pools6) = try Self.pools(addressPools)
        peering = nil
        self.announced = announced
    }

    /// For a host of a peered site. Nil when FRR has nothing to do there.
    public init?(
        site: DesiredSiteUplink?, agentID: String, addresses: [HostRouting.Address]
    ) throws(FRRConfigError) {
        guard let site, site.uplinkType == .peered else { return nil }
        guard let asNumber = site.optionalAsNumber, asNumber != 0 else { throw .missingASNumber }
        let peering = try FRRPeering(site: site, agentID: agentID, addresses: addresses)
        self.asNumber = asNumber
        loopback = peering.address
        loopback6 = nil
        links = []
        (pools, pools6) = try Self.pools(site.addressPools.values)
        self.peering = peering
        announced = []
    }

    private static func pools(_ addressPools: [String]) throws(FRRConfigError) -> ([IPv4CIDR], [IPv6CIDR]) {
        var pools: [IPv4CIDR] = []
        var pools6: [IPv6CIDR] = []
        for pool in addressPools {
            if let pool = IPv4CIDR(pool) {
                pools.append(pool)
            } else if let pool = IPv6CIDR(pool) {
                pools6.append(pool)
            } else {
                throw .invalidPool(pool)
            }
        }
        return (pools, pools6)
    }
}

public enum FRRConfigError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case missingASNumber
    case missingLoopback
    case missingLinks
    case noIPv4Neighbor
    case repeatedNeighbor
    case linkLocalNeighbor(String)
    case invalidPool(String)
    case missingPeerSecret
    case notAPeer(String)
    case missingPeerAddress(String)

    public var description: String {
        switch self {
        case .missingASNumber:
            "The site has no AS number, so this host cannot peer with the upstream routers"
        case .missingLoopback:
            "A host at a BGP site needs an IPv4 address in [host_uplink] loopback"
        case .missingLinks:
            "A host at a BGP site needs at least one upstream link in [host_uplink] links"
        case .noIPv4Neighbor:
            "Every entry in [host_uplink] links names an IPv6 neighbor, so this host cannot announce its IPv4 "
                + "addresses. Leave out the neighbor's address, or add its IPv4 address"
        case .repeatedNeighbor:
            "[host_uplink] links names the same neighbor address more than once"
        case .linkLocalNeighbor(let interface):
            // FRR can't tell which link such an address is on when it looks up
            // the next hop, and drops the routes.
            "The neighbor on link \(interface) has a link-local address. Leave the address out of [host_uplink] "
                + "links to peer over the link itself"
        case .invalidPool(let pool):
            "The site's address pool '\(pool)' is not an address range"
        case .missingPeerSecret:
            "The control plane sent no password for the sessions with the site's other hosts"
        case .notAPeer(let shared):
            "This host has no address in the subnet of the site's shared address \(shared), so it can't exchange "
                + "routes with the other hosts"
        case .missingPeerAddress(let address):
            "This host doesn't have the address \(address) anymore, which the site's other hosts know it by"
        }
    }
    public var errorDescription: String? { description }
}

extension UplinkLink {
    /// A session without addresses carries both families. One with an address
    /// carries that address's own, because the other needs next hops that the
    /// link may not have.
    fileprivate var carriesIPv4: Bool {
        if case .v6 = neighbor { false } else { true }
    }

    fileprivate var carriesIPv6: Bool {
        if case .v4 = neighbor { false } else { true }
    }

    /// What FRR calls this neighbor.
    public var peer: String { neighbor?.description ?? interface }
}

/// An FRR release, as far as Strato has to tell them apart.
public struct FRRVersion: Sendable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    /// The first release with `redistribute table-direct`.
    public static let minimum = FRRVersion(major: 10, minor: 0)
    static let linkLocalCapability = FRRVersion(major: 10, minor: 4)

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// Reads the `frr version 10.5.1` line at the top of a running config.
    public init?(runningConfig: String) {
        let prefix = "frr version "
        guard let line = runningConfig.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let parts = line.dropFirst(prefix.count).split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1].prefix(while: \.isNumber)) else {
            return nil
        }
        self.init(major: major, minor: minor)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.major, lhs.minor) < (rhs.major, rhs.minor) }
    public var description: String { "\(major).\(minor)" }
}

/// Writes FRR's config file.
///
/// `frr-reload.py` compares this text with what `show running-config` prints,
/// line by line, and undoes every line it doesn't find here. So the text must
/// also hold the lines FRR adds by itself.
public enum FRRConfigRenderer {
    static let header = "! Written by strato-agent, which overwrites changes made here."
    fileprivate static let withoutPools = "! The site's address pools are not known yet."
    static let filter = "STRATO-OUT4"
    static let filter6 = "STRATO-OUT6"
    private static let localRoutes = "STRATO-LOCAL"

    public static func render(_ config: FRRConfig, version: FRRVersion) -> String {
        if let peering = config.peering { return render(config, peering) }
        var lines = preamble
        if config.pools.isEmpty && config.pools6.isEmpty { lines.insert(withoutPools, at: 1) }
        lines += loopback(config) + ["!"]

        // Peering without addresses needs router advertisements. FRR turns them
        // on by itself, and a reload would turn them off again.
        for link in config.links where link.neighbor == nil {
            lines += [
                "interface \(link.interface)", " ipv6 nd ra-interval 10", " no ipv6 nd suppress-ra", "exit", "!",
            ]
        }
        lines += filters(config, loopback: "\(config.loopback)/32", loopback6: config.loopback6.map { "\($0)/128" })
        lines += [
            "router bgp \(config.asNumber)",
            " bgp router-id \(config.loopback)",
            " no bgp ebgp-requires-policy",
            " no bgp default ipv4-unicast",
            " bgp bestpath as-path multipath-relax",
        ]
        for link in config.links { lines += neighbor(link, version: version) }
        let tables = Set(config.announced.map(\.routeTable) + [AdvertiserRouter.routeTable]).sorted()
        lines += addressFamily(
            "ipv4", network: "\(config.loopback)/32", links: config.links.filter(\.carriesIPv4),
            tables: tables, filter: filter)
        if config.peersOverIPv6 {
            lines += addressFamily(
                "ipv6", network: config.loopback6.map { "\($0)/128" }, links: config.links.filter(\.carriesIPv6),
                tables: tables, filter: filter6)
        }
        lines += ["exit", "!"]
        return lines.joined(separator: "\n") + "\n"
    }

    static var preamble: [String] {
        [
            header,
            "! To manage FRR yourself, set manage = false under [frr] in the agent's config.",
            "frr defaults traditional",
            "log syslog informational",
            "!",
        ]
    }

    /// What the host may announce, in a route map for each family.
    static func filters(_ config: FRRConfig, loopback: String?, loopback6: String?) -> [String] {
        // Only single addresses: a whole pool announced by one host would draw
        // in traffic for the others. An announced network goes out as a whole and
        // not in parts.
        let subnets = config.announced.flatMap(\.routes)
        let prefixes =
            [loopback].compactMap { $0 }
            + config.pools.map { hostRoutes(in: "\($0.networkAddress)/\($0.prefix)", length: $0.prefix, of: 32) }
            + subnets.filter { !$0.isIPv6 }.map(\.subnet)
        var lines = prefixList(prefixes, family: "ip", name: filter)
        if config.peersOverIPv6 {
            let prefixes =
                [loopback6].compactMap { $0 }
                + config.pools6.map { hostRoutes(in: $0.description, length: $0.prefix, of: 128) }
                + subnets.filter(\.isIPv6).map(\.subnet)
            lines += prefixList(prefixes, family: "ipv6", name: filter6)
        }

        // Routes that started here have an empty AS path. Without this check the
        // host would pass one router's routes on to the other, because the other
        // hosts' addresses are in the same pools.
        lines += ["bgp as-path access-list \(localRoutes) seq 5 permit ^$", "!"]
        lines += routeMap(filter, family: "ip")
        if config.peersOverIPv6 { lines += routeMap(filter6, family: "ipv6") }
        return lines
    }

    /// What FRR has to have for the host to keep its loopback address.
    static func loopback(_ config: FRRConfig) -> [String] {
        guard config.peering == nil else { return [] }
        return ["interface lo", " ip address \(config.loopback)/32"]
            + (config.loopback6.map { [" ipv6 address \($0)/128"] } ?? []) + ["exit"]
    }

    private static func neighbor(_ link: UplinkLink, version: FRRVersion) -> [String] {
        let peer = link.peer
        var lines: [String]
        switch link.neighbor {
        case nil:
            lines = [" neighbor \(peer) interface remote-as external"]
            // FRR 10.4 and later print this default, and a reload would undo it.
            if version >= .linkLocalCapability { lines.append(" no neighbor \(peer) capability link-local") }
        case .v4, .v6:
            lines = [" neighbor \(peer) remote-as external"]
        }
        return lines + timing(peer)
    }

    /// How fast a session notices that the neighbor is gone.
    static func timing(_ peer: String) -> [String] {
        // FRR before 10.6.0 keeps a dead neighbor's routes for up to 30 seconds
        // after BFD notices, unless the neighbor has timers of its own.
        [" neighbor \(peer) bfd", " neighbor \(peer) timers 3 9", " neighbor \(peer) timers connect 10"]
    }

    private static func addressFamily(
        _ family: String, network: String?, links: [UplinkLink], tables: [Int], filter: String
    ) -> [String] {
        var lines = [" !", " address-family \(family) unicast"]
        if let network { lines.append("  network \(network)") }
        lines += tables.map { "  redistribute table-direct \($0)" }
        for link in links {
            lines += [
                "  neighbor \(link.peer) activate",
                // The site's hosts share an AS number, so a route from another
                // host already has this host's number in its path.
                "  neighbor \(link.peer) allowas-in 1",
                "  neighbor \(link.peer) route-map \(filter) out",
            ]
        }
        return lines + [" exit-address-family"]
    }

    private static func routeMap(_ name: String, family: String) -> [String] {
        [
            "route-map \(name) permit 10", " match as-path \(localRoutes)",
            " match \(family) address prefix-list \(name)", "exit", "!",
        ]
    }

    private static func hostRoutes(in prefix: String, length: Int, of bits: Int) -> String {
        length == bits ? prefix : "\(prefix) ge \(bits)"
    }

    /// The numbers come from the prefixes themselves. Counting up would renumber
    /// the entries after a new one, and a reload removes and adds each of those,
    /// which can withdraw addresses that didn't change.
    private static func prefixList(_ prefixes: [String], family: String, name: String) -> [String] {
        var entries: [UInt32: String] = [:]
        for prefix in Set(prefixes).sorted() {
            var number = max(1, UInt32(truncatingIfNeeded: FNV1a.hash64(prefix)))
            while entries[number] != nil { number = number == .max ? 1 : number + 1 }
            entries[number] = prefix
        }
        let lines = entries.sorted { $0.key < $1.key }
            .map { "\(family) prefix-list \(name) seq \($0.key) permit \($0.value)" }
        return lines + ["!"]
    }
}

/// Reads FRR config text that Strato may not have written.
public enum FRRConfigFile {
    /// Whether Strato wrote this file. The route map tells when the header is
    /// gone, which is what FRR's own `write` command does to the file.
    public static func isManaged(_ text: String) -> Bool {
        text.hasPrefix(FRRConfigRenderer.header) || text.contains("\nroute-map STRATO-OUT4 ")
    }

    /// Whether this is a first config, from before the agent knew its site.
    public static func lacksPools(_ text: String) -> Bool {
        isManaged(text) && text.contains(FRRConfigRenderer.withoutPools)
    }

    /// Whether the file only holds what FRR's packages put there, so that
    /// nobody loses anything when it is replaced.
    public static func isUntouched(_ text: String) -> Bool {
        let defaults = [
            "!", "#", "log ", "hostname ", "frr version ", "frr defaults ", "service integrated-vtysh-config",
            "line vty",
        ]
        return text.split(whereSeparator: \.isNewline).allSatisfy { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return line.isEmpty || defaults.contains(where: line.hasPrefix)
        }
    }

    /// `config` for `frr-reload.py`, given what FRR runs now.
    ///
    /// FRR refuses to delete the settings of an interface that exists, which
    /// would fail every reload after a link is taken out. An empty section makes
    /// the script remove the settings one by one instead.
    static func reloadable(_ config: String, running: String) -> String {
        func interfaces(_ text: String) -> [Substring] {
            text.split(separator: "\n").filter { $0.hasPrefix("interface ") }
        }
        let kept = Set(interfaces(config))
        return config
            + interfaces(running).filter { !kept.contains($0) }.map { "\($0)\nexit\n" }.joined()
    }
}
