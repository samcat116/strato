import Fluent
import SQLKit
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

    /// For a site's managers only: the project itself has all it needs.
    static let singleProjectWarning =
        "This site has no range of uplink addresses. Its one project with external access uses the address in the "
        + "agent's configuration and an external switch of its own, instead of the site's shared uplink switch. "
        + "Set a range before a second project needs external access."

    static let routedSiteWarning =
        "This site has no range of uplink addresses. Its projects can't reach the outside, and can't be reached, "
        + "until you set one."

    static let noIPv6Warning =
        "This network has only IPv6 and its site has no IPv6 uplink, so its guests can't reach the internet. Add an "
        + "IPv4 subnet, or ask a site administrator to set up IPv6."

    static func outdatedControllerWarning(_ controller: String) -> String {
        "The site's network controller '\(controller)' runs an agent that does not support uplink addresses "
            + "for each project, so projects with external access still share one address. Update that agent."
    }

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
        let reserved = try await reservedAddresses(site: site, on: db)

        var needsAddress = try await projectsWithExternalAccess(siteIDs: [siteID], on: db)[siteID] ?? []
        // Each family separately, and all of them before anything is assigned:
        // half of a dual-stack pair can still be valid when the other is not.
        var kept: [UUID: IPv4Address] = [:]
        var kept6: [UUID: IPv6Address] = [:]
        // The project's announcements stay in the same table when it gets another
        // address.
        let routeTables = Dictionary(
            rows.compactMap { row in row.routeTable.map { (row.$project.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        for row in rows where needsAddress.contains(row.$project.id) {
            if let address = IPv4Address(row.address), usable(range).contains(address.raw),
                !reserved.contains(address.raw)
            {
                kept[row.$project.id] = address
            }
            if let address6 = row.address6.flatMap(IPv6Address.init), range6?.contains(address6) == true,
                address6 != site.gatewayAddress6
            {
                kept6[row.$project.id] = address6
            }
        }
        for row in rows {
            let projectID = row.$project.id
            let isValid =
                kept[projectID] != nil && (row.address6 == nil) == (range6 == nil)
                && (range6 == nil || kept6[projectID] != nil)
            if isValid {
                needsAddress.remove(projectID)
            } else {
                try await row.delete(on: db)
            }
        }

        var used = reserved.union(kept.values.map(\.raw))
        var used6 = Set(kept6.values).union([site.gatewayAddress6].compactMap { $0 })
        for projectID in needsAddress.sorted(by: { $0.uuidString < $1.uuidString }) {
            let address = try kept[projectID] ?? freeAddress(in: range, used: used, siteName: site.name)
            let address6 = try range6.map { range6 in
                try kept6[projectID] ?? freeAddress(in: range6, used: used6, siteName: site.name)
            }
            used.insert(address.raw)
            if let address6 { used6.insert(address6) }
            try await SiteUplinkAddress(
                siteID: siteID, projectID: projectID, address: address.description,
                address6: address6?.description, routeTable: routeTables[projectID]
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
        let advanced = try await advanceExternalNetworks(siteID: siteID, except: [], on: db)
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        guard let site = try await Site.find(siteID, on: db) else {
            throw Abort(.notFound, reason: "Site no longer exists")
        }
        site.uplinkCIDR = range.cidr
        site.uplinkCIDR6 = range.cidr6
        try SiteUplinkService.assertRangeFits(site)
        try SiteUplinkPeering.assertOutside([], site: site)
        try await site.save(on: db)
        // Networks that got external access while this waited for the lock. From
        // here on others wait for it before they are assigned an address. An
        // update of one of these rows can deadlock with this, which the caller's
        // transaction retry handles.
        _ = try await advanceExternalNetworks(siteID: siteID, except: advanced, on: db)
        try await refresh(siteID: siteID, on: db)
        try await NetworkAnnouncementService.assertSiteAllowsAnnouncements(siteID: siteID, on: db)
    }

    /// Give the site's networks with external access a new generation, and
    /// return their IDs.
    static func advanceExternalNetworks(
        siteID: UUID, except done: Set<UUID>, on db: any Database
    ) async throws -> Set<UUID> {
        let networkIDs = try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id == siteID).filter(\.$externalAccess == true).sort(\.$id).all(\.$id)
        for networkID in networkIDs where !done.contains(networkID) {
            _ = try await DesiredStateGenerationWriter.advanceOrThrow(
                schema: LogicalNetwork.schema, id: networkID, resource: "Network", on: db)
        }
        return done.union(networkIDs)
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

    /// Floating IPs that are already allocated at the site, its pools' gateways
    /// and its own. A pool often covers the whole provider subnet, so the range may
    /// lie inside one.
    private static func reservedAddresses(site: Site, on db: any Database) async throws -> Set<UInt32> {
        let pools = try await FloatingIPPool.query(on: db)
            .filter(\.$site.$id == site.requireID()).with(\.$floatingIPs).all()
        return Set(
            pools.flatMap { pool in pool.floatingIPs.map(\.address) + [pool.gateway].compactMap { $0 } }
                .compactMap { IPv4Address($0)?.raw } + [site.gatewayAddress?.raw].compactMap { $0 })
    }

    /// Refuse a floating IP pool whose gateway or allocated addresses a project
    /// router at the site already has. The caller holds the site's
    /// `floatingIPSiteAdmission` lock, so no router gets one of them meanwhile.
    static func assertNotAssigned(_ addresses: [String], siteID: UUID, on db: any Database) async throws {
        let requested = Set(addresses.compactMap { IPv4Address($0)?.raw })
        guard !requested.isEmpty else { return }
        let taken = try await SiteUplinkAddress.query(on: db).filter(\.$site.$id == siteID).all()
            .filter { IPv4Address($0.address).map { requested.contains($0.raw) } == true }
            .map(\.address).sorted()
        guard taken.isEmpty else {
            throw Abort(
                .conflict,
                reason:
                    "The site's project routers already use \(taken.joined(separator: ", ")) as uplink addresses, so the pool cannot have them. Change the site's range of uplink addresses first."
            )
        }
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

    // MARK: - Moving to the shared uplink switch

    /// Ask the site's network controller to move the project routers that still
    /// have a switch of their own (STR-439). Asking again while it is at it
    /// changes nothing, and after a failure starts another attempt.
    static func requestMove(siteID: UUID, on db: any Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        guard let site = try await Site.find(siteID, on: db) else {
            throw Abort(.notFound, reason: "Site no longer exists")
        }
        let rows = try await SiteUplinkAddress.query(on: db).filter(\.$site.$id == siteID).all()
        let projects = try await projectsWithExternalAccess(siteIDs: [siteID], on: db)[siteID] ?? []
        guard site.uplinkCIDR != nil, projects.isSubset(of: rows.map(\.$project.id)) else {
            throw Abort(
                .conflict,
                reason: "Each project router needs an uplink address of its own first. Set the site's range.")
        }
        guard site.$networkControllerAgent.id != nil else {
            throw Abort(.conflict, reason: "The site has no network controller to move its project routers.")
        }
        // All of them, because each can become the network controller.
        let sql = try db.requireSQL()
        let outdated = try await sql.raw(
            """
            SELECT name FROM agents
            WHERE site_id = \(bind: siteID)
                AND NOT protocol_capabilities::jsonb
                    @> to_jsonb(\(bind: AgentProtocolCompatibility.uplinkSwitchMove)::text)
            ORDER BY name
            """
        ).all(decodingColumn: "name", as: String.self)
        guard outdated.isEmpty else {
            throw Abort(
                .conflict,
                reason:
                    "These agents do not support moving project routers: \(outdated.joined(separator: ", ")). Update them first."
            )
        }
        guard site.uplinkMoveAttempt == 0 || rows.contains(where: { $0.failedMoveAttempt == site.uplinkMoveAttempt })
        else { return }
        site.uplinkMoveAttempt += 1
        try await site.save(on: db)
    }

    /// Store what the site's network controller reports about a project's router.
    static func record(
        _ observed: ObservedUplinkSwitch, siteID: UUID, projectID: UUID, on db: any Database
    ) async throws {
        let sql = try db.requireSQL()
        let failedAttempt = observed.optionalFailedMoveAttempt.map(Int.init)
        let error = observed.optionalMoveError
        try await sql.raw(
            """
            UPDATE site_uplink_addresses
            SET on_uplink_switch = \(bind: observed.isShared), failed_move_attempt = \(bind: failedAttempt),
                move_error = \(bind: error)
            WHERE site_id = \(bind: siteID) AND project_id = \(bind: projectID)
                AND (on_uplink_switch, failed_move_attempt, move_error)
                    IS DISTINCT FROM (\(bind: observed.isShared), \(bind: failedAttempt)::bigint, \(bind: error)::text)
            """
        ).run()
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
        private var outdatedControllers: [UUID: String] = [:]
        private(set) var nat64: [UUID: SiteNAT64]
        private var sitesWithoutIPv6: Set<UUID> = []

        fileprivate init(
            rows: [SiteUplinkAddress], sharingSites: Set<UUID>, outdatedControllers: [UUID: String],
            sitesWithoutIPv6: Set<UUID>, nat64: [UUID: SiteNAT64] = [:]
        ) {
            self.rows = Dictionary(
                uniqueKeysWithValues: rows.map { (Key(siteID: $0.$site.id, projectID: $0.$project.id), $0) })
            self.sharingSites = sharingSites
            self.outdatedControllers = outdatedControllers
            self.sitesWithoutIPv6 = sitesWithoutIPv6
            self.nat64 = nat64
        }

        /// Nil for a network without external access, whose router has no uplink,
        /// and while the site's network controller cannot apply the address.
        func assignment(for network: LogicalNetwork) -> SiteUplinkAddress? {
            guard network.externalAccess, outdatedControllers[network.$site.id] == nil else { return nil }
            return rows[Key(siteID: network.$site.id, projectID: network.$project.id)]
        }

        func warning(for network: LogicalNetwork) -> String? {
            guard network.externalAccess else { return nil }
            if network.subnet == nil, sitesWithoutIPv6.contains(network.$site.id) { return noIPv6Warning }
            if let controller = outdatedControllers[network.$site.id] {
                return outdatedControllerWarning(controller)
            }
            return sharingSites.contains(network.$site.id) ? sharedAddressWarning : nil
        }
    }

    static func index(for networks: [LogicalNetwork], on db: any Database) async throws -> Index {
        let siteIDs = Array(Set(networks.filter(\.externalAccess).map { $0.$site.id }))
        guard !siteIDs.isEmpty else {
            return Index(rows: [], sharingSites: [], outdatedControllers: [:], sitesWithoutIPv6: [])
        }
        let rows = try await assignments(for: networks, on: db)
        let sites = try await Site.query(on: db).filter(\.$id ~~ siteIDs).all()
        let sharing = sites.filter { $0.uplinkCIDR == nil }.compactMap(\.id)
        let projects = sharing.isEmpty ? [:] : try await projectsWithExternalAccess(siteIDs: sharing, on: db)
        return Index(
            rows: rows, sharingSites: Set(projects.filter { $0.value.count > 1 }.keys),
            outdatedControllers: try await outdatedControllers(siteIDs: siteIDs, on: db),
            sitesWithoutIPv6: Set(
                sites.filter {
                    $0.hasIPv6Uplink == false && !($0.uplinkType == .lan && $0.nat64 == .gateway)
                }.compactMap(\.id)),
            nat64: Dictionary(uniqueKeysWithValues: try sites.map { (try $0.requireID(), $0.nat64 ?? .off) }))
    }

    /// The names of network controllers that would ignore the addresses, by site.
    ///
    /// Only the controller matters, because it writes all routers of its site. A
    /// sync is still sent to one that is outdated: requiring the capability there
    /// would also stop the VMs on that host from converging.
    private static func outdatedControllers(
        siteIDs: [UUID], on db: any Database
    ) async throws -> [UUID: String] {
        let sql = try db.requireSQL()
        struct Row: Decodable {
            let id: UUID
            let name: String
        }
        // Null capabilities: the agent has not registered, so it runs no routers.
        let rows = try await sql.raw(
            """
            SELECT sites.id, agents.name FROM sites
            JOIN agents ON agents.id = sites.network_controller_agent_id
            WHERE sites.id = ANY(\(bind: siteIDs)) AND sites.uplink_cidr IS NOT NULL
                AND NOT agents.protocol_capabilities::jsonb
                    @> to_jsonb(\(bind: AgentProtocolCompatibility.uplinkAddresses)::text)
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.name) })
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
        let outdated = try await outdatedControllers(siteIDs: [siteID], on: db)[siteID]
        return SiteUplinkAddressesResponse(
            cidr: site.uplinkCIDR, cidr6: site.uplinkCIDR6,
            addresses: rows.map { row in
                let hasFailed = row.failedMoveAttempt == site.uplinkMoveAttempt
                return .init(
                    projectId: row.$project.id, projectName: row.project.name, address: row.address,
                    address6: row.address6,
                    uplinkSwitch: row.onUplinkSwitch.map { isShared in
                        isShared ? .shared : site.uplinkMoveAttempt == 0 || hasFailed ? .own : .moving
                    },
                    moveError: hasFailed ? row.moveError : nil)
            }.sorted { ($0.projectName, $0.projectId.uuidString) < ($1.projectName, $1.projectId.uuidString) },
            warning: outdated.map(outdatedControllerWarning)
                ?? (site.uplinkCIDR == nil ? missingRangeWarning(site, projects: projects.count) : nil))
    }

    private static func missingRangeWarning(_ site: Site, projects: Int) -> String? {
        switch projects {
        case 0: nil
        case _ where site.uplinkType?.isRouted == true: routedSiteWarning
        case 1: singleProjectWarning
        default: sharedAddressWarning
        }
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
