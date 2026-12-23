import Fluent
import StratoShared
import Vapor

/// Gives each project router at a site its own address on the uplink (STR-425).
///
/// Routers that share one address also share the MAC derived from it, so the
/// provider bridge delivers replies to whichever router spoke last. A site that
/// serves more than one project therefore needs a range to assign from. Without
/// one, the routers use the single address in the agent's `[ovn_uplink]`
/// configuration, which is right for a site with one project.
enum SiteUplinkAddressService {
    /// Bounded so that excluding the range from floating IP allocation stays cheap.
    static let prefixRange = 20...30
    static let prefixRange6 = 96...126

    static let sharedAddressWarning =
        "This site has no range of uplink addresses, so its projects with external access share one address. "
        + "Outbound replies can get lost, and only one project can be reached from outside. "
        + "A site administrator can give the site a range of uplink addresses."

    // MARK: - Assignment

    /// Make the site's rows match its range and the projects that have a network
    /// with external access there.
    ///
    /// Call it inside the transaction that changes either one, after the change
    /// is written. Addresses that are still valid stay as they are, because
    /// static routes outside Strato point at them.
    static func refresh(siteID: UUID, on db: any Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        guard let site = try await Site.find(siteID, on: db) else { return }
        let rows = try await SiteUplinkAddress.query(on: db).filter(\.$site.$id == siteID).all()
        guard let range = site.uplinkCIDR.flatMap(IPv4CIDR.init) else {
            for row in rows { try await row.delete(on: db) }
            return
        }
        let range6 = site.uplinkCIDR6.flatMap(IPv6CIDR.init)
        let reserved = try await reservedAddresses(siteID: siteID, on: db)

        var needsAddress = try await projectsWithExternalAccess(siteIDs: [siteID], on: db)[siteID] ?? []
        var kept: [SiteUplinkAddress] = []
        for row in rows {
            let isValid =
                needsAddress.contains(row.$project.id)
                && IPv4Address(row.address).map { usable(range).contains($0.raw) && !reserved.contains($0.raw) } == true
                && (row.address6 == nil) == (range6 == nil)
                && row.address6.flatMap(IPv6Address.init).map { range6?.contains($0) == true } != false
            if isValid {
                kept.append(row)
                needsAddress.remove(row.$project.id)
            } else {
                try await row.delete(on: db)
            }
        }

        var used = reserved.union(kept.compactMap { IPv4Address($0.address)?.raw })
        var used6 = Set(kept.compactMap { $0.address6.flatMap(IPv6Address.init) })
        for projectID in needsAddress.sorted(by: { $0.uuidString < $1.uuidString }) {
            // Keep the half of a dual-stack pair that did not have to change.
            let previous = rows.first { $0.$project.id == projectID }
            let address =
                try previous.flatMap { IPv4Address($0.address) }
                .flatMap { usable(range).contains($0.raw) && !used.contains($0.raw) ? $0 : nil }
                ?? freeAddress(in: range, used: used, siteName: site.name)
            let address6 = try range6.map { range6 in
                try previous.flatMap { $0.address6.flatMap(IPv6Address.init) }
                    .flatMap { range6.contains($0) && !used6.contains($0) ? $0 : nil }
                    ?? freeAddress(in: range6, used: used6, siteName: site.name)
            }
            used.insert(address.raw)
            if let address6 { used6.insert(address6) }
            try await SiteUplinkAddress(
                siteID: siteID, projectID: projectID, address: address.description,
                address6: address6?.description
            ).save(on: db)
        }
    }

    /// Set or remove the site's range and assign from it.
    static func setRange(
        _ range: (cidr: String?, cidr6: String?), siteID: UUID, on db: any Database
    ) async throws {
        // Network rows before the site's lock, the order network updates use.
        // Agents drop a sync that is older than one they applied, so a network
        // whose router moves to another address needs a new generation.
        let networks = try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id == siteID).filter(\.$externalAccess == true).sort(\.$id).all()
        for network in networks {
            try await DesiredStateGenerationWriter.advanceOrThrow(
                schema: LogicalNetwork.schema, id: network.requireID(), resource: "Network", on: db)
        }
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        guard let site = try await Site.find(siteID, on: db) else {
            throw Abort(.notFound, reason: "Site no longer exists")
        }
        site.uplinkCIDR = range.cidr
        site.uplinkCIDR6 = range.cidr6
        try await site.save(on: db)
        try await refresh(siteID: siteID, on: db)
    }

    /// Canonical forms of a requested range.
    static func validated(_ request: UpdateSiteUplinkAddressesRequest) throws -> (cidr: String?, cidr6: String?) {
        guard let cidr = request.cidr else {
            guard request.cidr6 == nil else {
                throw Abort(.badRequest, reason: "cidr6 needs cidr: every uplink has an IPv4 address")
            }
            return (nil, nil)
        }
        guard let range = IPv4CIDR(cidr), prefixRange.contains(range.prefix) else {
            throw Abort(
                .badRequest,
                reason: "cidr must be an IPv4 range from /\(prefixRange.lowerBound) to /\(prefixRange.upperBound)")
        }
        let canonical = "\(range.networkAddress)/\(range.prefix)"
        guard let cidr6 = request.cidr6 else { return (canonical, nil) }
        guard let range6 = IPv6CIDR(cidr6), prefixRange6.contains(range6.prefix) else {
            throw Abort(
                .badRequest,
                reason: "cidr6 must be an IPv6 range from /\(prefixRange6.lowerBound) to /\(prefixRange6.upperBound)")
        }
        return (canonical, "\(range6.networkAddress)/\(range6.prefix)")
    }

    /// Floating IPs that are already allocated at the site, and its pools'
    /// gateways. A pool often covers the whole provider subnet, so the range may
    /// lie inside one.
    private static func reservedAddresses(siteID: UUID, on db: any Database) async throws -> Set<UInt32> {
        let pools = try await FloatingIPPool.query(on: db)
            .filter(\.$site.$id == siteID).with(\.$floatingIPs).all()
        return Set(
            pools.flatMap { pool in pool.floatingIPs.map(\.address) + [pool.gateway].compactMap { $0 } }
                .compactMap { IPv4Address($0)?.raw })
    }

    /// Without the first and last address, which a range at the edge of the
    /// provider subnet cannot use.
    private static func usable(_ range: IPv4CIDR) -> Range<UInt32> {
        range.firstHost.raw..<(range.networkAddress.raw | ~range.mask)
    }

    private static func freeAddress(
        in range: IPv4CIDR, used: Set<UInt32>, siteName: String
    ) throws -> IPv4Address {
        guard let free = usable(range).first(where: { !used.contains($0) }) else {
            throw exhausted("\(range.networkAddress)/\(range.prefix)", siteName: siteName)
        }
        return IPv4Address(raw: free)
    }

    private static func freeAddress(
        in range: IPv6CIDR, used: Set<IPv6Address>, siteName: String
    ) throws -> IPv6Address {
        let base = range.networkAddress
        let last = base.lo | (UInt64.max >> UInt64(range.prefix - 64))
        for lo in (base.lo + 1)...last {
            let candidate = IPv6Address(hi: base.hi, lo: lo)
            if !used.contains(candidate) { return candidate }
        }
        throw exhausted(range.description, siteName: siteName)
    }

    private static func exhausted(_ range: String, siteName: String) -> Abort {
        Abort(
            .conflict,
            reason:
                "Site '\(siteName)' has no free uplink address for another project with external access: every address in \(range) is taken. A site administrator can set a larger range, or the network can be created without external access."
        )
    }

    // MARK: - Reading

    /// What a page of networks reports about its routers' uplink addresses.
    struct Index {
        private struct Key: Hashable {
            let siteID: UUID
            let projectID: UUID
        }
        private var rows: [Key: SiteUplinkAddress] = [:]
        private var sharingSites: Set<UUID> = []

        fileprivate init(rows: [SiteUplinkAddress], sharingSites: Set<UUID>) {
            self.rows = Dictionary(
                uniqueKeysWithValues: rows.map { (Key(siteID: $0.$site.id, projectID: $0.$project.id), $0) })
            self.sharingSites = sharingSites
        }

        /// Nil for a network without external access: its router has no uplink.
        func assignment(for network: LogicalNetwork) -> SiteUplinkAddress? {
            guard network.externalAccess else { return nil }
            return rows[Key(siteID: network.$site.id, projectID: network.$project.id)]
        }

        func warning(for network: LogicalNetwork) -> String? {
            network.externalAccess && sharingSites.contains(network.$site.id) ? sharedAddressWarning : nil
        }
    }

    static func index(for networks: [LogicalNetwork], on db: any Database) async throws -> Index {
        let siteIDs = Array(Set(networks.filter(\.externalAccess).map { $0.$site.id }))
        guard !siteIDs.isEmpty else { return Index(rows: [], sharingSites: []) }
        let rows = try await assignments(for: networks, on: db)
        let sharing = try await Site.query(on: db)
            .filter(\.$id ~~ siteIDs).filter(\.$uplinkCIDR == nil).all(\.$id)
        let projects = sharing.isEmpty ? [:] : try await projectsWithExternalAccess(siteIDs: sharing, on: db)
        return Index(rows: rows, sharingSites: Set(projects.filter { $0.value.count > 1 }.keys))
    }

    /// The rows that apply to `networks`, for desired state.
    static func assignments(for networks: [LogicalNetwork], on db: any Database) async throws -> [SiteUplinkAddress] {
        let external = networks.filter(\.externalAccess)
        guard !external.isEmpty else { return [] }
        return try await SiteUplinkAddress.query(on: db)
            .filter(\.$site.$id ~~ Set(external.map { $0.$site.id }))
            .filter(\.$project.$id ~~ Set(external.map { $0.$project.id }))
            .all()
    }

    static func response(for siteID: UUID, on db: any Database) async throws -> SiteUplinkAddressesResponse {
        guard let site = try await Site.find(siteID, on: db) else { throw Abort(.notFound) }
        let rows = try await SiteUplinkAddress.query(on: db)
            .filter(\.$site.$id == siteID).with(\.$project).all()
        let projects = try await projectsWithExternalAccess(siteIDs: [siteID], on: db)[siteID] ?? []
        return SiteUplinkAddressesResponse(
            cidr: site.uplinkCIDR, cidr6: site.uplinkCIDR6,
            addresses: rows.map {
                .init(
                    projectId: $0.$project.id, projectName: $0.project.name, address: $0.address,
                    address6: $0.address6)
            }.sorted { ($0.projectName, $0.projectId.uuidString) < ($1.projectName, $1.projectId.uuidString) },
            warning: site.uplinkCIDR == nil && projects.count > 1 ? sharedAddressWarning : nil)
    }

    private static func projectsWithExternalAccess(
        siteIDs: [UUID], on db: any Database
    ) async throws -> [UUID: Set<UUID>] {
        let networks = try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id ~~ siteIDs).filter(\.$externalAccess == true)
            .field(\.$site.$id).field(\.$project.$id).unique().all()
        return Dictionary(grouping: networks) { $0.$site.id }.mapValues { Set($0.map { $0.$project.id }) }
    }
}
