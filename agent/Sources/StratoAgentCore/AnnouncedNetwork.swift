import Foundation
import StratoShared

/// A project network whose private subnets a BGP site announces (STR-448).
///
/// The project's own router announces them, not the hosts' advertiser routers:
/// OVN installs its routes only on the host that is the project's active
/// gateway, which is the one that has to receive the traffic.
public struct AnnouncedNetwork: Equatable, Sendable {
    /// A subnet, and the project router's address of the same family.
    public struct Route: Equatable, Sendable {
        /// In canonical form.
        public let subnet: String
        public let nextHop: String

        var isIPv6: Bool { subnet.contains(":") }
    }

    public let networkID: UUID
    /// The project's kernel table. OVN writes the subnets to it on the gateway
    /// host, and FRR announces it.
    public let routeTable: Int
    public let routes: [Route]

    /// Nil when it can't be announced: a type or an address this agent doesn't
    /// know, or a table that belongs to something else.
    public init?(_ network: SiteUplinkAnnouncedNetwork) {
        guard let id = UUID(uuidString: network.networkID), network.announcementType == .routes,
            let table = Int(exactly: network.routeTable), Self.isUsable(table: table)
        else { return nil }
        networkID = id
        routeTable = table
        var routes: [Route] = []
        if !network.subnet.isEmpty {
            guard let subnet = IPv4CIDR(network.subnet), let nextHop = IPv4Address(network.nextHop) else { return nil }
            routes.append(Route(subnet: "\(subnet.networkAddress)/\(subnet.prefix)", nextHop: nextHop.description))
        }
        if let subnet6 = network.optionalSubnet6.flatMap(IPv6CIDR.init),
            let nextHop6 = network.optionalNextHop6.flatMap(IPv6Address.init)
        {
            routes.append(Route(subnet: subnet6.description, nextHop: nextHop6.description))
        }
        guard !routes.isEmpty else { return nil }
        self.routes = routes
    }

    /// In the order of their networks' IDs.
    public static func list(from site: DesiredSiteUplink?) -> [AnnouncedNetwork] {
        guard let site, site.uplinkType == .bgp else { return [] }
        return site.announcedNetworks.values.compactMap(AnnouncedNetwork.init)
            .sorted { $0.networkID.uuidString < $1.networkID.uuidString }
    }

    /// `site` with the announcements of `networks` as `previous` had them. For
    /// networks whose state in a sync is older than the one already applied.
    public static func keeping(
        _ networks: Set<UUID>, from previous: DesiredSiteUplink?, in site: DesiredSiteUplink?
    ) -> DesiredSiteUplink? {
        guard !networks.isEmpty, var site, let previous else { return site }
        func isKept(_ network: SiteUplinkAnnouncedNetwork) -> Bool {
            UUID(uuidString: network.networkID).map(networks.contains) ?? false
        }
        site.announcedNetworks.values =
            site.announcedNetworks.values.filter { !isKept($0) } + previous.announcedNetworks.values.filter(isKept)
        return site
    }

    /// FRR takes numbers up to 65535, and 253 to 255 are the kernel's.
    private static func isUsable(table: Int) -> Bool {
        (1...65535).contains(table) && !(253...255).contains(table) && table != AdvertiserRouter.routeTable
    }

    // MARK: - OVN

    /// What makes a project's router write its announced networks to `table`.
    /// Its ports name the networks, with `portOptions`.
    static func routerOptions(table: Int) -> [String: String] {
        [
            "dynamic-routing": "true",
            // Routes that FRR learned are the kernel's, not OVN's.
            "dynamic-routing-no-learning": "true",
            "dynamic-routing-vrf-id": String(table),
        ]
    }

    /// Announce the subnets of this router port.
    static let portOptions = ["dynamic-routing-redistribute": "connected"]

    /// `options` of a project's router or of one of its ports, with `wanted` in
    /// place of what was there about dynamic routing.
    public static func options(_ options: [String: String]?, replacedBy wanted: [String: String]) -> [String: String] {
        (options ?? [:]).filter { !isDynamicRouting($0.key) }.merging(wanted) { $1 }
    }

    private static func isDynamicRouting(_ option: String) -> Bool {
        // The last two are from the `[ovn_dynamic_routing]` of older agents.
        option.hasPrefix("dynamic-routing") || option == "routing-protocols" || option == "routing-protocol-redirect"
    }

    /// The options of the routers that announce something, and of their ports.
    public struct RouterPlan: Equatable, Sendable {
        /// By the names of the networks' router ports.
        private let tables: [String: Int]

        public init(_ networks: [AnnouncedNetwork]) {
            tables = Dictionary(
                networks.map { (OVNNaming.routerPortName(networkId: $0.networkID), $0.routeTable) },
                uniquingKeysWith: { first, _ in first })
        }

        public var isEmpty: Bool { tables.isEmpty }

        public func options(forPort name: String) -> [String: String] {
            tables[name] == nil ? [:] : AnnouncedNetwork.portOptions
        }

        /// For the router that has `ports`. All of a project's networks have the
        /// same table.
        public func options(forRouterWith ports: [String]) -> [String: String] {
            ports.compactMap { tables[$0] }.min().map(AnnouncedNetwork.routerOptions) ?? [:]
        }
    }

    // MARK: - This host

    /// Why this host can't route the network's subnets to OVN: it uses part of
    /// them itself, and would lose that.
    ///
    /// The control plane can't check this. It doesn't know the networks that a
    /// host is on.
    public func conflict(with host: HostRouting) -> String? {
        for route in routes {
            if let address = host.addresses.first(where: { Self.contains(route.subnet, $0.ip) }) {
                return "\(route.subnet) contains this host's address \(address.ip) on \(address.device)"
            }
            for used in host.routes where used.origin != HostNetworkStep.routeOrigin && used.destination != "default" {
                // Another host announces the subnet itself to this one.
                guard used.destination != route.subnet || used.origin == "kernel" else { continue }
                let isPart = Self.contains(route.subnet, used.destination)
                let isAround = used.origin == "kernel" && Self.contains(used.destination, route.subnet)
                guard isPart || isAround else { continue }
                return "\(route.subnet) overlaps \(used.destination), which this host reaches through "
                    + (used.device ?? "another route")
            }
            if let gateway = host.routes.compactMap(\.gateway).first(where: { gateway in
                // The project router's own address is outside its networks.
                Self.contains(route.subnet, gateway)
            }) {
                return "\(route.subnet) contains \(gateway), which this host routes through"
            }
        }
        return nil
    }

    /// Whether the range `outer` holds all of `inner`, an address or a range.
    private static func contains(_ outer: String, _ inner: String) -> Bool {
        let inner = inner.contains("/") ? inner : inner + (inner.contains(":") ? "/128" : "/32")
        if let outer = IPv4CIDR(outer), let inner = IPv4CIDR(inner) {
            return outer.prefix <= inner.prefix && outer.contains(inner.base)
        }
        if let outer = IPv6CIDR(outer), let inner = IPv6CIDR(inner) {
            return outer.prefix <= inner.prefix && outer.contains(inner.base)
        }
        return false
    }
}
