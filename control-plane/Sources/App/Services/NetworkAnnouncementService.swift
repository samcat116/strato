import Fluent
import StratoShared
import Vapor

/// Announces a project's private subnets at a BGP site, so that outside clients
/// reach its VMs without a static route (STR-448).
///
/// All projects at a site share one routing table outside, so a range can belong
/// to one of them only. `conflict` holds that rule. Everything that can break it
/// checks it under the site's `floatingIPSiteAdmission` lock.
enum NetworkAnnouncementService {
    /// The kernel tables on a site's hosts that projects' routes go to. The site's
    /// own addresses are in table 4200, and `NetworkResolverEndpoint` has the ones
    /// from 20000 up.
    static let routeTables = 10001...14000

    /// Announcing any other range could take traffic away from its real owner.
    private static let privateRanges = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"]
        .compactMap(IPv4CIDR.init)
    private static let privateRange6 = IPv6CIDR("fc00::/7")

    // MARK: - Changing

    /// Returns the network, and whether the setting was a different one.
    static func set(
        _ kind: NetworkAnnouncementKind?, networkID: UUID, on db: any Database
    ) async throws -> (network: LogicalNetwork, changed: Bool) {
        // The network's row before the site's lock, the order network updates use.
        guard
            case .applied = try await DesiredStateGenerationWriter.lockCurrent(
                schema: LogicalNetwork.schema, id: networkID, on: db),
            let network = try await LogicalNetwork.find(networkID, on: db)
        else { throw Abort(.notFound, reason: "Network no longer exists") }
        guard network.announcement != kind else { return (network, false) }
        if kind != nil { try assertCanAnnounce(network) }

        // Agents drop a sync that is older than one they applied, and the
        // network's floating IPs change with the setting.
        network.generation = try await DesiredStateGenerationWriter.advanceOrThrow(
            schema: LogicalNetwork.schema, id: networkID, resource: "Network", on: db)
        network.announcement = kind
        let siteID = network.$site.id
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        try await network.save(on: db)
        guard kind != nil else { return (network, true) }

        switch try await conflict(siteID: siteID, about: networkID, on: db) {
        case nil: break
        case .notBGP:
            throw Abort(.conflict, reason: "Only a site of type BGP can announce a network, and this network's is not")
        case .noRange:
            throw Abort(
                .conflict,
                reason: "The site has no range of uplink addresses. A site administrator has to set one first, so "
                    + "that this project's router gets an address of its own")
        case .noRange6(let name):
            throw Abort(
                .conflict,
                reason: "Network '\(name)' has only IPv6, and the site has no IPv6 uplink with a range of addresses "
                    + "to announce it from")
        case .networks(let first, let second):
            let (own, other) = first.networkID == networkID ? (first, second) : (second, first)
            // Another project's network is not this caller's to see.
            let owner = other.projectID == own.projectID ? "network '\(other.name)'" : "a network of another project"
            throw Abort(
                .conflict,
                reason: "\(own.range) overlaps \(other.range), which the site already announces for \(owner). "
                    + "Outside clients could not tell the two apart")
        case .site(let subnet, let range):
            throw Abort(
                .conflict, reason: "\(subnet.range) overlaps \(range), which the site uses for its outside addresses")
        }
        if let site = try await Site.find(siteID, on: db), try await SiteUplinkService.hasOutdatedHosts(site, on: db) {
            // Their names are for those who manage the site. They see them there.
            throw Abort(
                .conflict,
                reason: "Some of the site's hosts run an agent that is too old to announce networks. A site "
                    + "administrator has to update them first")
        }
        try await assignRouteTable(projectID: network.$project.id, siteID: siteID, on: db)
        return (network, true)
    }

    private static func assertCanAnnounce(_ network: LogicalNetwork) throws {
        guard network.externalAccess else {
            throw Abort(
                .conflict, reason: "Network '\(network.name)' has no external access, so its router has no uplink")
        }
        guard network.gateway != nil || network.gateway6 != nil else {
            throw Abort(.conflict, reason: "Network '\(network.name)' has no gateway, so nothing routes to it")
        }
        for subnet in Subnet.all(of: network) where !subnet.isPrivate {
            throw Abort(
                .conflict,
                reason: "\(subnet.range) is not a private range. Announcing it could take traffic away from the "
                    + "network that owns it")
        }
    }

    /// Refuse a change of what the site announces for a network. Doing it in one
    /// step would skip the checks for the new subnet.
    static func assertNotAnnounced(_ network: LogicalNetwork, toChange property: String) throws {
        guard network.announcement == nil else {
            throw Abort(
                .conflict,
                reason: "The site announces network '\(network.name)'. Turn that off before changing its \(property)")
        }
    }

    private static func assignRouteTable(projectID: UUID, siteID: UUID, on db: any Database) async throws {
        let rows = try await SiteUplinkAddress.query(on: db).filter(\.$site.$id == siteID).all()
        guard let row = rows.first(where: { $0.$project.id == projectID }) else {
            throw Abort(.conflict, reason: "This project's router has no uplink address at the site yet")
        }
        guard row.routeTable == nil else { return }
        let used = Set(rows.compactMap(\.routeTable))
        guard let free = routeTables.first(where: { !used.contains($0) }) else {
            throw Abort(.conflict, reason: "The site already announces networks of \(routeTables.count) projects")
        }
        row.routeTable = free
        try await row.save(on: db)
    }

    // MARK: - The rule

    /// One subnet of an announced network.
    struct Subnet: Sendable {
        let networkID: UUID
        let projectID: UUID
        let name: String
        let range: String

        static func all(of network: LogicalNetwork) -> [Subnet] {
            [network.subnet, network.subnet6].compactMap { $0 }.map {
                Subnet(
                    networkID: network.id ?? UUID(), projectID: network.$project.id, name: network.name, range: $0)
            }
        }

        var isPrivate: Bool {
            if let range = IPv4CIDR(range) {
                return privateRanges.contains { $0.prefix <= range.prefix && $0.contains(range.base) }
            }
            guard let range = IPv6CIDR(range), let privateRange6 else { return false }
            return privateRange6.prefix <= range.prefix && privateRange6.contains(range.base)
        }

        func overlaps(_ other: String) -> Bool {
            if let range = IPv4CIDR(range), let other = IPv4CIDR(other) { return range.overlaps(other) }
            if let range = IPv6CIDR(range), let other = IPv6CIDR(other) { return range.overlaps(other) }
            return false
        }
    }

    enum Conflict {
        case notBGP
        case noRange
        /// For the named network, which has no IPv4.
        case noRange6(String)
        case networks(Subnet, Subnet)
        case site(Subnet, range: String)
    }

    /// Why the site can't announce its announced networks as things stand in this
    /// transaction. The caller holds the site's `floatingIPSiteAdmission` lock.
    /// With `about`, only what concerns that network.
    private static func conflict(
        siteID: UUID, about networkID: UUID? = nil, on db: any Database
    ) async throws -> Conflict? {
        let networks = try await announcedNetworks(siteID: siteID, on: db)
        let subnets = networks.flatMap(Subnet.all)
        guard !subnets.isEmpty, let site = try await Site.find(siteID, on: db) else { return nil }
        guard site.uplinkType == .bgp else { return .notBGP }
        guard site.uplinkCIDR != nil else { return .noRange }
        if site.uplinkGateway6 == nil || site.uplinkCIDR6 == nil,
            let network = networks.first(where: { $0.subnet == nil && (networkID == nil || $0.id == networkID) })
        {
            return .noRange6(network.name)
        }

        let pools = try await FloatingIPPool.query(on: db).filter(\.$site.$id == siteID).all().map(\.cidr)
        let ranges =
            (pools + [site.uplinkCIDR, site.uplinkCIDR6, site.uplinkGateway, site.uplinkGateway6].compactMap { $0 })
            .sorted()
        for (index, subnet) in subnets.enumerated() where networkID == nil || subnet.networkID == networkID {
            if let range = ranges.first(where: subnet.overlaps) { return .site(subnet, range: range) }
            // Against all others when it is about one network, and each pair once
            // otherwise.
            let others = networkID == nil ? Array(subnets[(index + 1)...]) : subnets
            if let other = others.first(where: { $0.networkID != subnet.networkID && subnet.overlaps($0.range) }) {
                return .networks(subnet, other)
            }
        }
        return nil
    }

    /// Refuse a change to the site or its floating IP pools that its announced
    /// networks don't allow. Call it after the change is written.
    static func assertSiteAllowsAnnouncements(siteID: UUID, on db: any Database) async throws {
        let reason: String
        switch try await conflict(siteID: siteID, on: db) {
        case nil: return
        case .notBGP:
            reason = "The site announces private networks, which only a site of type BGP can do"
        case .noRange:
            reason = "The site announces private networks, whose routers need the range of uplink addresses"
        case .noRange6(let name):
            reason =
                "The site announces network '\(name)', which has only IPv6 and needs the IPv6 uplink with its range "
                + "of addresses"
        case .networks(let first, let second):
            reason = "The site announces both \(first.range) and \(second.range), which overlap"
        case .site(let subnet, let range):
            reason =
                "\(range) overlaps \(subnet.range), the private subnet that the site announces for network "
                + "'\(subnet.name)'"
        }
        throw Abort(.conflict, reason: reason + ". Turn off the announcement of those networks first")
    }

    // MARK: - Desired state

    /// What the site's agents announce. Only a BGP site has any.
    static func desired(at site: Site, on db: any Database) async throws -> [SiteUplinkAnnouncedNetwork] {
        guard site.uplinkType == .bgp else { return [] }
        let networks = try await announcedNetworks(siteID: site.requireID(), on: db)
        let assignments = Dictionary(
            try await SiteUplinkAddressService.assignments(for: networks, on: db).map { ($0.$project.id, $0) },
            uniquingKeysWith: { first, _ in first })
        return try networks.compactMap { network in
            guard let kind = network.announcement, let assignment = assignments[network.$project.id],
                let table = assignment.routeTable.flatMap(UInt32.init(exactly:))
            else { return nil }
            // IPv6 needs both: the subnet, and a next hop for it.
            let subnet6 = assignment.address6 == nil ? nil : network.subnet6
            guard network.subnet != nil || subnet6 != nil else { return nil }
            return SiteUplinkAnnouncedNetwork(
                networkId: try network.requireID(), type: kind.wireType, routeTable: table, subnet: network.subnet,
                nextHop: assignment.address, subnet6: subnet6, nextHop6: subnet6 == nil ? nil : assignment.address6)
        }
    }

    /// In the order of their IDs, or an unchanged site would look changed.
    private static func announcedNetworks(siteID: UUID, on db: any Database) async throws -> [LogicalNetwork] {
        try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id == siteID).filter(\.$announcement != nil).filter(\.$externalAccess == true)
            .sort(\.$id).all()
    }
}
