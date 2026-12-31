import Fluent
import StratoShared
import Vapor

/// Sites (availability zones) group agents that share one OVN deployment, so
/// a logical network pinned to a site can span its nodes (issue #343).
struct SiteController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let sites = routes.grouped("api", "sites")
        sites.get(use: listSites)
        sites.post(use: createSite)
        sites.get(":siteId", use: getSite)
        sites.put(":siteId", use: updateSite)
        sites.put(":siteId", "burstable-policy", use: updateBurstablePolicy)
        sites.delete(":siteId", use: deleteSite)
        sites.get(":siteId", "uplink", use: getUplink)
        sites.put(":siteId", "uplink", use: updateUplink)
        sites.get(":siteId", "uplink-addresses", use: getUplinkAddresses)
        sites.put(":siteId", "uplink-addresses", use: updateUplinkAddresses)
        sites.post(":siteId", "uplink-addresses", "move", use: moveToUplinkSwitch)
        // Membership for agents that already exist; new nodes join via the
        // registration token's `siteId` instead.
        sites.post(":siteId", "agents", ":agentId", use: assignAgent)
    }

    // MARK: - Authorization
    //
    // Site topology is infrastructure, same trust level as agent management:
    // moving an agent between sites or re-pointing the network controller
    // changes which node authors a site's whole SDN. Delegated to the owning
    // org (manage_agents / site#manage); system admins retain full access.

    /// `agent:createSite` on the org/OU scope a new site is being created under
    /// (system admins pass through the evaluator's tier-1 policy).
    private func requireCreateSite(_ req: Request, scope: OrganizationScope) async throws {
        try await req.authorize(
            "agent:createSite", on: scope.checkNode, "You don't have permission to manage sites for this organization")
    }

    /// `manage` on the agent (resolved through the agent's parent scope). Site
    /// membership changes need this ON TOP of site#manage: with agents and
    /// sites delegated to different OUs of one org, a sibling-OU site admin
    /// shares the root org but must not move an agent the evaluator wouldn't
    /// let them manage.
    private func requireAgentManage(_ req: Request, agent: Agent) async throws {
        try await req.authorize(
            "agent:manage", on: IAMNode(type: .agent, id: try agent.requireID()),
            "You don't have 'manage' permission on this agent")
    }

    /// Trim a free-text metadata string, mapping blank input to nil so a
    /// whitespace-only value never masquerades as "set".
    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Validates the descriptive metadata shared by create and update. Cheap,
    /// range-and-length only — location is advisory, so the bar is "not
    /// obviously garbage", not canonical correctness.
    private static func validateMetadata(
        latitude: Double?, longitude: Double?, locationLabel: String?, regionCode: String?
    ) throws {
        // Coordinates are only meaningful as a pair.
        guard (latitude == nil) == (longitude == nil) else {
            throw Abort(.badRequest, reason: "latitude and longitude must be provided together")
        }
        if let latitude, !(-90...90).contains(latitude) {
            throw Abort(.badRequest, reason: "latitude must be between -90 and 90")
        }
        if let longitude, !(-180...180).contains(longitude) {
            throw Abort(.badRequest, reason: "longitude must be between -180 and 180")
        }
        if let label = normalized(locationLabel), label.count > 200 {
            throw Abort(.badRequest, reason: "locationLabel must be 200 characters or fewer")
        }
        if let region = normalized(regionCode), region.count > 64 {
            throw Abort(.badRequest, reason: "regionCode must be 64 characters or fewer")
        }
    }

    /// GET /api/sites
    /// Query params: organization_id (optional) — narrows to one org's hierarchy;
    /// limit/offset (optional) — select the page.
    func listSites(req: Request) async throws -> PagedResponse<SiteResponse> {
        let paging = try ListPaging.decode(from: req)
        let sites = try await visibleSites(req: req)
        return paging.page(sites)
    }

    /// Every site the caller may read, by name, ready for slicing.
    func visibleSites(req: Request) async throws -> [SiteResponse] {
        let orgFilter = try await OrganizationAccessService.organizationListFilter(on: req)

        var query = try Site.query(on: req.db).filter(req.metadataFilters()).sort(\.$name).sort(\.$id)
        if let orgFilter {
            query = query.group(.or) { group in
                group.filter(\.$organization.$id == orgFilter.organizationID)
                if !orgFilter.organizationalUnitIDs.isEmpty {
                    group.filter(\.$organizationalUnit.$id ~~ orgFilter.organizationalUnitIDs)
                }
            }
        }
        let sites = try await query.all()

        // Every caller is filtered the same way, admins included: the
        // `platform-system-admin` tier-1 policy is what lets them see the whole
        // fleet, so their view is a decision the evaluator made — logged, and
        // narrowable by a policy that blocks — rather than a check they skipped.
        // The org filter above narrows the query first, so an admin who asks
        // for one org's sites does not get every org's back.
        // One batched decision for the page (#687) rather than a full
        // evaluation per site.
        let readable = try await req.canFilter(
            "site:read", on: sites.compactMap { $0.id.map { IAMNode(type: .site, id: $0) } })
        let visible = sites.filter { site in
            site.id.map { readable.contains(IAMNode(type: .site, id: $0)) } ?? false
        }
        // One batched read for the page's designated controllers (issue #833
        // adds their health to the response) rather than a lookup per site.
        let controllerIDs = Set(visible.compactMap { $0.$networkControllerAgent.id })
        let controllers =
            controllerIDs.isEmpty
            ? []
            : try await Agent.query(on: req.db).filter(\.$id ~~ Array(controllerIDs)).all()
        let byID = Dictionary(uniqueKeysWithValues: controllers.compactMap { agent in agent.id.map { ($0, agent) } })
        let burstable = try await Self.burstableBackends(ofSites: visible.compactMap(\.id), on: req.db)
        let instant = try await ClusterClock.read(on: req.db)
        return try visible.map { site in
            try SiteResponse(
                from: site,
                controller: site.$networkControllerAgent.id.flatMap { byID[$0] },
                burstableBackends: site.id.flatMap { burstable[$0] } ?? [],
                at: instant)
        }
    }

    func getSite(req: Request) async throws -> SiteResponse {
        let site = try await req.authorizedSite(action: "site:read")
        let controller = try await Self.controller(of: site, on: req.db)
        let instant = try await ClusterClock.read(on: req.db)
        return try SiteResponse(
            from: site, controller: controller,
            burstableBackends: try await Self.burstableBackends(of: site, on: req.db), at: instant)
    }

    /// The designated controller's row, for the health fields `SiteResponse`
    /// carries. Nil when the site designates none — or when the designation
    /// dangles at a deleted agent, which the column allows (no FK).
    private static func controller(of site: Site, on db: Database) async throws -> Agent? {
        guard let controllerID = site.$networkControllerAgent.id else { return nil }
        return try await Agent.find(controllerID, on: db)
    }

    /// What each site's online hosts can enforce for the burstable class. Whether
    /// a host takes more work right now also depends on its pressure and free
    /// capacity, which placement decides.
    private static func burstableBackends(
        ofSites siteIDs: [UUID], on db: Database
    ) async throws -> [UUID: [WorkloadResourceClassBackend]] {
        guard !siteIDs.isEmpty else { return [:] }
        let agents = try await Agent.query(on: db)
            .filter(\.$site.$id ~~ siteIDs).filter(\.$status == .online).all()
        return Dictionary(grouping: agents, by: { $0.$site.id }).mapValues { hosts in
            [.qemuVM, .jailedFirecrackerSandbox].filter { backend in
                hosts.contains {
                    BurstableHostEvidence.supports(backend, enforcement: $0.resourceClassEnforcement ?? [])
                }
            }
        }
    }

    private static func burstableBackends(
        of site: Site, on db: Database
    ) async throws -> [WorkloadResourceClassBackend] {
        let siteID = try site.requireID()
        return try await burstableBackends(ofSites: [siteID], on: db)[siteID] ?? []
    }

    func createSite(req: Request) async throws -> SiteResponse {
        let create = try req.content.decodeValidated(CreateSiteRequest.self)

        guard
            let scope = try OrganizationScope.from(
                organizationID: create.organizationId, organizationalUnitID: create.organizationalUnitId)
        else {
            throw Abort(.badRequest, reason: "Either organizationId or organizationalUnitId is required")
        }
        try await scope.validateExists(on: req.db)
        try await requireCreateSite(req, scope: scope)

        try Self.validateMetadata(
            latitude: create.latitude, longitude: create.longitude,
            locationLabel: create.locationLabel, regionCode: create.regionCode)

        let labels = try await req.authorizedInitialLabels(
            create.labels, in: scope.checkNode, creatingWith: "agent:createSite")
        let site = Site(
            name: create.name,
            description: create.description,
            status: create.status ?? .active,
            latitude: create.latitude,
            longitude: create.longitude,
            locationLabel: Self.normalized(create.locationLabel),
            regionCode: Self.normalized(create.regionCode),
            annotations: create.annotations ?? [:],
            organizationScope: scope)
        do {
            try await site.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // Surface the unique-name violation as a client error, matching
            // the registration-token conflict behavior.
            throw Abort(.conflict, reason: "A site named '\(create.name)' already exists")
        }

        // A freshly created site designates nobody yet.
        return try SiteResponse(
            from: site, controller: nil, burstableBackends: [], at: try await ClusterClock.read(on: req.db))
    }

    struct UpdateBurstablePolicy: Content {
        let expectedRevision: Int64
        let policy: WorkloadResourceClassPolicy
    }

    /// Operators edit individual settings from a snapshot. Lock and reload the
    /// site before comparing revisions, then write just the policy column.
    func updateBurstablePolicy(req: Request) async throws -> SiteResponse {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        let update = try req.content.decode(UpdateBurstablePolicy.self)
        guard update.policy.kind == .burstable, update.expectedRevision > 0 else {
            throw Abort(.badRequest, reason: "A burstable policy and a positive revision are required")
        }
        let site = try await req.db.transaction { db -> Site in
            try await Site.lockMembership(siteID, for: .update, on: db)
            guard let fresh = try await Site.find(siteID, on: db) else { throw Abort(.notFound) }
            let old = try fresh.resourceClasses()[1]
            guard old.revision == update.expectedRevision else {
                throw Abort(.conflict, reason: "The burstable policy changed. Reload it and retry your edit.")
            }
            if old.policy != update.policy {
                fresh.burstableResourceClass = try Self.replacementPolicy(update.policy, for: old, siteID: siteID)
                try await fresh.save(on: db)
            }
            return fresh
        }
        return try SiteResponse(
            from: site, controller: try await Self.controller(of: site, on: req.db),
            burstableBackends: try await Self.burstableBackends(of: site, on: req.db),
            at: try await ClusterClock.read(on: req.db))
    }

    private static func replacementPolicy(
        _ policy: WorkloadResourceClassPolicy, for old: WorkloadResourceClassSnapshot, siteID: UUID
    ) throws -> WorkloadResourceClassSnapshot {
        guard old.revision < Int64.max else {
            throw Abort(.conflict, reason: "Resource class revision exhausted")
        }
        return try WorkloadResourceClassSnapshot(
            classID: UUID(protocolString: old.classID), siteID: siteID, revision: old.revision + 1, policy: policy)
    }

    func updateSite(req: Request) async throws -> SiteResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        let update = try req.content.decodeValidated(UpdateSiteRequest.self)
        let instant = try await ClusterClock.read(on: req.db)

        try Self.validateMetadata(
            latitude: update.latitude, longitude: update.longitude,
            locationLabel: update.locationLabel, regionCode: update.regionCode)

        let oldControllerID = site.$networkControllerAgent.id
        let oldStatus = site.status
        let oldBurstableClass = site.burstableResourceClass

        site.description = update.description
        site.$networkControllerAgent.id = update.networkControllerAgentId
        // Full-replace for descriptive fields; `status` is the exception — an
        // omitted status leaves the current lifecycle untouched (see
        // `UpdateSiteRequest`).
        if let status = update.status { site.status = status }
        site.latitude = update.latitude
        site.longitude = update.longitude
        site.locationLabel = Self.normalized(update.locationLabel)
        site.regionCode = Self.normalized(update.regionCode)
        let labels = try await req.authorizedMetadataChange(
            update.labels, annotations: update.annotations, to: site, at: IAMNode(type: .site, id: site.requireID()))
        try await req.db.transaction { db in
            let siteID = try site.requireID()
            try await Site.lockMembership(siteID, for: .update, on: db)
            if let controllerId = update.networkControllerAgentId {
                guard let agent = try await Agent.find(controllerId, on: db) else {
                    throw Abort(.badRequest, reason: "Agent \(controllerId) does not exist")
                }
                // The controller authors the site's shared NB over its local
                // socket; an agent outside the site is connected to some other
                // (or no) OVN deployment and would silently reconcile nothing.
                guard agent.$site.id == site.id else {
                    throw Abort(
                        .badRequest,
                        reason: "Agent '\(agent.name)' is not a member of this site; assign it to the site first")
                }
                // A designation the sync path won't honor is a silent outage: a
                // non-overlay (user-mode/SLIRP) agent has no OVN network service
                // to reconcile with, so peers stay non-authoritative and the
                // site's networks are realized nowhere.
                guard agent.supportsInterVMNetworking(at: instant) else {
                    throw Abort(
                        .badRequest,
                        reason:
                            "Agent '\(agent.name)' has no overlay (OVN) networking capability and cannot author site topology"
                    )
                }
                // Only for a new designation: a standing one must not block
                // other changes to the site.
                if controllerId != oldControllerID,
                    try await IPv6OnlyNetworkSupport.isOutdated(agentID: controllerId, for: siteID, on: db)
                {
                    throw Abort(
                        .conflict,
                        reason: IPv6OnlyNetworkSupport.reason(
                            [agent.name], consequence: "This site has such a network. Update the agent first"))
                }
            }

            guard let fresh = try await Site.find(siteID, on: db) else { throw Abort(.notFound) }
            if update.status == nil { site.status = fresh.status }
            site.burstableResourceClass = fresh.burstableResourceClass
            if let policy = update.burstableResourcePolicy {
                let old = try fresh.resourceClasses()[1]
                if old.policy != policy {
                    site.burstableResourceClass = try Self.replacementPolicy(policy, for: old, siteID: siteID)
                }
            }
            try await site.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
        }
        // Ceph gets new hosts and disks only while the site is active.
        _ = try await ManagedCephCluster.replan(siteID: site.requireID(), on: req.db)

        // Topology authority may have moved. The save above advanced the
        // site's network-controller epoch if it did (a database trigger,
        // STR-378), so the new controller's sync carries a larger epoch than
        // anything the old one holds. The new controller claims it in the
        // shared NB before writing, and from then on every write the old one
        // still has in flight is rejected by ovsdb-server, so the handover is
        // safe however the two agents' passes interleave. The nudge only makes
        // both learn about it sooner. What only describes the site, such as its
        // labels, never reaches an agent, so changing just that rings nobody.
        if site.$networkControllerAgent.id != oldControllerID || site.status != oldStatus
            || site.burstableResourceClass != oldBurstableClass
        {
            try await req.application.agentService.syncDesiredState(of: .sites([site.requireID()]))
        }

        let controller = try await Self.controller(of: site, on: req.db)
        return try SiteResponse(
            from: site, controller: controller,
            burstableBackends: try await Self.burstableBackends(of: site, on: req.db), at: instant)
    }

    func deleteSite(req: Request) async throws -> HTTPStatus {
        let site = try await req.authorizedSite(action: "site:manage")
        let siteId = try site.requireID()

        // Refuse while anything references the site: a cascade would silently
        // flip agents back to the legacy per-node model and unpin networks
        // that VMs were placed against.
        let agentCount = try await Agent.query(on: req.db).filter(\.$site.$id == siteId).count()
        guard agentCount == 0 else {
            throw Abort(.conflict, reason: "Site has \(agentCount) agent(s); remove them first")
        }
        let networkCount = try await LogicalNetwork.query(on: req.db).filter(\.$site.$id == siteId).count()
        guard networkCount == 0 else {
            throw Abort(.conflict, reason: "Site has \(networkCount) network(s) pinned to it; delete them first")
        }
        // The FK would silently SET NULL the pin, turning a site-scoped pool
        // into an unpinned one — a scope change that bypasses the pool-overlap
        // validation (an unpinned pool conflicts with *every* site's pools).
        let poolCount = try await FloatingIPPool.query(on: req.db).filter(\.$site.$id == siteId).count()
        guard poolCount == 0 else {
            throw Abort(
                .conflict,
                reason: "Site has \(poolCount) floating IP pool(s) pinned to it; move or delete them first")
        }
        let cephClusterCount = try await CephCluster.query(on: req.db)
            .filter(\.$site.$id == siteId).count()
        guard cephClusterCount == 0 else {
            throw Abort(.conflict, reason: "Site has a registered Ceph cluster; remove it first")
        }
        guard try await ObjectStorageGateway.query(on: req.db).filter(\.$site.$id == siteId).count() == 0 else {
            throw Abort(.conflict, reason: "Site has an object storage gateway; remove it first")
        }

        try await site.delete(on: req.db)
        return .noContent
    }

    /// GET /api/sites/:siteId/uplink. `site:manage`, because it names every host
    /// of the site.
    func getUplink(req: Request) async throws -> SiteUplinkResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        return try await SiteUplinkService.response(for: site.requireID(), on: req.db)
    }

    /// PUT /api/sites/:siteId/uplink
    func updateUplink(req: Request) async throws -> SiteUplinkResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        let siteID = try site.requireID()
        let request = try req.content.decodeValidated(UpdateSiteUplinkRequest.self)
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await SiteUplinkService.update(
                request, siteID: siteID, secrets: req.secretsEncryption, on: db)
        }
        await req.application.agentService.syncDesiredState(of: .sites([siteID]))
        return try await SiteUplinkService.response(for: siteID, on: req.db)
    }

    /// GET /api/sites/:siteId/uplink-addresses. `site:manage`, because the list
    /// names every project at the site.
    func getUplinkAddresses(req: Request) async throws -> SiteUplinkAddressesResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        return try await SiteUplinkAddressService.response(for: site.requireID(), on: req.db)
    }

    /// PUT /api/sites/:siteId/uplink-addresses
    func updateUplinkAddresses(req: Request) async throws -> SiteUplinkAddressesResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        let siteID = try site.requireID()
        let request = try req.content.decodeValidated(UpdateSiteUplinkAddressesRequest.self)
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await SiteUplinkAddressService.setRange(
                (request.cidr, request.cidr6), siteID: siteID, on: db)
        }
        await req.application.agentService.syncDesiredState(of: .sites([siteID]))
        return try await SiteUplinkAddressService.response(for: siteID, on: req.db)
    }

    /// POST /api/sites/:siteId/uplink-addresses/move
    func moveToUplinkSwitch(req: Request) async throws -> SiteUplinkAddressesResponse {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await SiteUplinkAddressService.requestMove(siteID: siteID, on: db)
        }
        await req.application.agentService.syncDesiredState(of: .sites([siteID]))
        return try await SiteUplinkAddressService.response(for: siteID, on: req.db)
    }

    func assignAgent(req: Request) async throws -> AgentResponse {
        let site = try await req.authorizedSite(action: "site:manage")
        let agentId = try req.requireUUIDParameter("agentId", reason: "Invalid agent ID")
        guard let agent = try await Agent.find(agentId, on: req.db) else {
            throw Abort(.notFound, reason: "Agent not found")
        }
        try await requireAgentManage(req, agent: agent)
        let targetSiteId = try site.requireID()

        // A site is one OVN deployment owned by one scope; its members must
        // live within that scope. Root-org equality is not enough: an OU-B
        // site admitting a sibling OU-A agent would run OU-B's site-pinned
        // VMs on capacity managed through OU-A. Rescope the agent first.
        guard let siteScope = site.organizationScope,
            let agentScope = agent.organizationScope,
            try await siteScope.contains(agentScope, on: req.db)
        else {
            throw Abort(
                .conflict,
                reason: "Agent is not owned by this site's organization scope; reassign the agent first")
        }

        // Changing site while the agent hosts VMs is the same hazard the
        // removal path guards: the old site's controller scopes its networks
        // by current membership, so networks referenced only by this agent's
        // still-running VMs would drop out of the old shared NB. Require a
        // drain first.
        let currentSiteId = agent.$site.id
        try await req.db.transaction { db in
            // A live migration picks its target among the members of a site.
            try await Site.lockMembership(currentSiteId, for: .update, on: db)
            guard try await Agent.find(agentId, on: db)?.$site.id == currentSiteId else {
                throw Abort(.conflict, reason: "The agent's site changed in the meantime. Try again.")
            }
            // A move is a removal from the old site too, so it must honor the same
            // invariant as agent deregistration: never orphan a site's topology authority.
            // Overwriting site_id while another site still designates this agent as
            // its network controller would leave that site pointing at a
            // non-member, silently stopping reconciliation of all its networks.
            let orphanedControllerships = try await Site.query(on: db)
                .filter(\.$networkControllerAgent.$id == agentId)
                .filter(\.$id != targetSiteId)
                .count()
            guard orphanedControllerships == 0 else {
                throw Abort(
                    .conflict,
                    reason:
                        "Agent is another site's network controller; designate a replacement controller there first")
            }

            if agent.$site.id != targetSiteId {
                let hostedVMs = try await VM.query(on: db)
                    .filter(\.$hypervisorId == agentId.uuidString)
                    .count()
                guard hostedVMs == 0 else {
                    throw Abort(
                        .conflict,
                        reason: "Agent hosts \(hostedVMs) VM(s); migrate or delete them before changing its site")
                }
                let hostedSandboxes = try await Sandbox.query(on: db)
                    .filter(\.$hypervisorId == agentId.uuidString)
                    .count()
                guard hostedSandboxes == 0 else {
                    throw Abort(
                        .conflict,
                        reason:
                            "Agent hosts \(hostedSandboxes) sandbox(es); delete them before changing its site")
                }
                try await VMMigration.requireNoneActive(on: agent, before: "changing its site", db: db)
                try await ManagedCephCluster.requireNoPart(of: agent, before: "changing its site", on: db)
                try await SiteUplinkService.assertCanJoin(site, agentID: agentId, on: db)
                if try await IPv6OnlyNetworkSupport.isOutdated(agentID: agentId, for: targetSiteId, on: db) {
                    throw Abort(
                        .conflict,
                        reason: IPv6OnlyNetworkSupport.reason(
                            [agent.name], consequence: "This site has such a network. Update the agent first"))
                }
            }

            agent.$site.id = targetSiteId
            try await agent.save(on: db)
        }
        let instant = try await ClusterClock.read(on: req.db)
        // The other way an agent joins a site (registration is the first): a
        // site with no designated controller reconciles no topology, so its
        // first OVN-capable member takes the job rather than leaving the
        // operator to discover the requirement from agent logs (issue #743).
        await SiteNetworkAuthority.designateIfUnset(
            agent: agent, siteID: targetSiteId, at: instant, on: req.db, logger: req.logger)
        await req.application.agentService.syncDesiredState(of: .sites([currentSiteId, targetSiteId]))
        return try AgentResponse(
            from: agent,
            targetVersion: AgentVersionTarget.version(configuration: req.controlPlaneConfiguration),
            at: instant)
    }

}
