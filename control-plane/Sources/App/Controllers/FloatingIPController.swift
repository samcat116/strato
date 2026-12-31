import Fluent
import SQLKit
import StratoShared
import Vapor

/// Floating IPs (issue #344): external address pools plus per-address
/// allocations attached to VM NICs. An attached floating IP is pushed to the
/// site's network-controller agent on the desired-state sync and realized as
/// an OVN `dnat_and_snat` rule on the NIC's network router.
///
/// Pools are infrastructure (scoped like sites: org-or-OU owner, required
/// site pin); allocations are project resources (scoped like networks).
struct FloatingIPController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let pools = routes.grouped("api", "floating-ip-pools")
        pools.get(use: listPools)
        pools.post(use: createPool)
        pools.get(":poolId", use: getPool)
        pools.put(":poolId", use: updatePool)
        pools.delete(":poolId", use: deletePool)

        let floatingIPs = routes.grouped("api", "floating-ips")
        floatingIPs.get(use: listFloatingIPs)
        floatingIPs.post(use: allocateFloatingIP).supportsIdempotency()
        floatingIPs.get(":floatingIpId", use: getFloatingIP)
        floatingIPs.delete(":floatingIpId", use: releaseFloatingIP)
        floatingIPs.put(":floatingIpId", use: updateFloatingIP)
        floatingIPs.post(":floatingIpId", "attach", use: attachFloatingIP)
        floatingIPs.post(":floatingIpId", "detach", use: detachFloatingIP)
    }

    // MARK: - Pools (infrastructure, site-style authz)

    /// `agent:createFloatingIPPool` on the org/OU scope a pool is being created under —
    /// the same trust level as site management: a pool decides which external
    /// addresses a site answers for.
    private func requireCreatePool(_ req: Request, scope: OrganizationScope) async throws {
        try await req.authorize(
            "agent:createFloatingIPPool", on: scope.checkNode,
            "You don't have permission to manage floating IP pools for this organization")
    }

    /// `manage` on the site being pinned (resolved through the site's parent
    /// scope). Pinning a pool occupies the site's address-overlap scope, so
    /// authorizing only the pool's own org/OU would let one tenant's admin
    /// claim (and block) another tenant's site.
    private func requireSiteManage(_ req: Request, site: Site) async throws {
        try await req.authorize(
            "site:manage", on: IAMNode(type: .site, id: try site.requireID()),
            "You don't have 'manage' permission on this site")
    }

    /// The IAM action standing for pool `view`/`manage`: a pool's access *is*
    /// its owning scope's access (`view = parent->view_*`,
    /// `manage = parent->manage_*`), so the check evaluates on the owning
    /// org/folder node. The pool itself has no node in the IAM tree.
    private static func poolScopeCheck(_ scope: OrganizationScope, manage: Bool) -> (action: String, node: IAMNode) {
        switch scope {
        case .organization:
            return (manage ? "org:update" : "org:read", scope.checkNode)
        case .organizationalUnit:
            return (manage ? "folder:update" : "folder:read", scope.checkNode)
        }
    }

    /// The scope-level permission a pool operation stands for, through the
    /// evaluator.
    private func requirePoolPermission(_ req: Request, pool: FloatingIPPool, manage: Bool) async throws {
        guard let scope = pool.organizationScope else {
            // Rows predating scoping belong to no organization, so they are
            // decided on the platform node, which only system admins reach
            // (mirroring scopeless quotas).
            try await req.requirePlatformAction(
                manage ? "platform:manageFloatingIPPools" : "floatingip:read",
                "This floating IP pool has no owning organization")
            return
        }
        let check = Self.poolScopeCheck(scope, manage: manage)
        try await req.authorize(
            check.action, on: check.node,
            "You don't have '\(manage ? "manage" : "view")' permission on this floating IP pool")
    }

    private func findPool(_ req: Request) async throws -> FloatingIPPool {
        let poolId = try req.requireUUIDParameter("poolId", reason: "Invalid pool ID")
        guard let pool = try await FloatingIPPool.find(poolId, on: req.db) else {
            throw Abort(.notFound, reason: "Floating IP pool not found")
        }
        return pool
    }

    /// GET /api/floating-ip-pools
    /// Query params: limit/offset (optional) — select the page.
    @Sendable
    func listPools(req: Request) async throws -> PagedResponse<FloatingIPPoolResponse> {
        let paging = try ListPaging.decode(from: req)
        let pools = try await visiblePools(req: req)
        return paging.page(pools)
    }

    /// Every pool the caller may read, by name, ready for slicing.
    func visiblePools(req: Request) async throws -> [FloatingIPPoolResponse] {
        let pools = try await FloatingIPPool.query(on: req.db).sort(\.$name).sort(\.$id).all()
        guard !pools.isEmpty else {
            // Nothing to decide, which the evaluator's batch path records.
            _ = try await req.canFilter("floatingip:list", on: [])
            return []
        }

        // One filter for everyone: a scoped pool is an evaluator check on its
        // org/OU, which the tier-1 `platform-system-admin` policy answers for
        // admins — so an admin's full view is a logged, block-bound
        // decision rather than a skipped check. A scopeless pool is decided on
        // the platform node, as in `requirePoolPermission`.
        //
        // Which read action a pool stands for depends on the kind of scope
        // owning it (`org:read` vs `folder:read`), so the page costs one
        // batched decision per action (#687) instead of one evaluation per
        // pool. Unioning the two verdict sets is unambiguous because the node
        // type determines the action: an Organization node is only ever asked
        // `org:read`, a folder node only ever `folder:read`.
        var nodesByAction: [String: [IAMNode]] = [:]
        for pool in pools {
            guard let scope = pool.organizationScope else { continue }
            let check = Self.poolScopeCheck(scope, manage: false)
            nodesByAction[check.action, default: []].append(check.node)
        }
        var readable: Set<IAMNode> = []
        // Sorted so the decision log records the two batches in a stable order.
        for (action, nodes) in nodesByAction.sorted(by: { $0.key < $1.key }) {
            readable.formUnion(try await req.canFilter(action, on: nodes))
        }
        let hasScopeless = pools.contains { $0.organizationScope == nil }
        let listsScopeless = hasScopeless ? try await req.can("floatingip:list", on: .platform) : false
        let visible = pools.filter { pool in
            guard let scope = pool.organizationScope else { return listsScopeless }
            return readable.contains(Self.poolScopeCheck(scope, manage: false).node)
        }

        // One grouped count for the page rather than a COUNT per pool.
        let counts = try await FloatingIP.counts(
            groupedBy: \.$pool, in: try visible.map { try $0.requireID() }, on: req.db)
        return try visible.map { pool in
            try FloatingIPPoolResponse(from: pool, allocatedCount: counts[pool.requireID()] ?? 0)
        }
    }

    /// POST /api/floating-ip-pools
    @Sendable
    func createPool(req: Request) async throws -> FloatingIPPoolResponse {
        let create = try req.content.decodeValidated(CreateFloatingIPPoolRequest.self)

        guard
            let scope = try OrganizationScope.from(
                organizationID: create.organizationId, organizationalUnitID: create.organizationalUnitId)
        else {
            throw Abort(.badRequest, reason: "Either organizationId or organizationalUnitId is required")
        }
        try await scope.validateExists(on: req.db)
        try await requireCreatePool(req, scope: scope)

        let (cidr, gateway) = try Self.validatePoolAddressing(cidr: create.cidr, gateway: create.gateway)

        let siteId = create.siteId
        guard let site = try await Site.find(siteId, on: req.db) else {
            throw Abort(.badRequest, reason: "Site \(siteId) does not exist")
        }
        try await requireSiteManage(req, site: site)

        let pool = FloatingIPPool(
            name: create.name, cidr: cidr, gateway: gateway, siteID: siteId, organizationScope: scope)
        do {
            try await req.db.transaction { db in
                try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteId), on: db)
                try await Self.assertNoPoolOverlap(cidr: cidr, siteId: siteId, excluding: nil, on: db)
                // Read again, because the lock covers the site's settings.
                if let site = try await Site.find(siteId, on: db) {
                    try SiteUplinkPeering.assertOutside([cidr], site: site)
                }
                try await SiteUplinkAddressService.assertNotAssigned(
                    [gateway].compactMap { $0 }, siteID: siteId, on: db)
                try await pool.save(on: db)
                try await NetworkAnnouncementService.assertSiteAllowsAnnouncements(siteID: siteId, on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // Names are unique per owner (STR-105), so this only ever reports a
            // collision inside the caller's own scope — it can't be used to
            // probe another tenant's pool names.
            throw Abort(
                .conflict,
                reason: "A floating IP pool named '\(create.name)' already exists in this organization scope")
        }

        // Every agent of the site is told its pools (STR-433).
        await req.application.agentService.syncDesiredState(of: .sites([siteId]))
        return try FloatingIPPoolResponse(from: pool, allocatedCount: 0)
    }

    /// GET /api/floating-ip-pools/:poolId
    @Sendable
    func getPool(req: Request) async throws -> FloatingIPPoolResponse {
        let pool = try await findPool(req)
        try await requirePoolPermission(req, pool: pool, manage: false)
        let count = try await FloatingIP.query(on: req.db)
            .filter(\.$pool.$id == pool.requireID())
            .count()
        return try FloatingIPPoolResponse(from: pool, allocatedCount: count)
    }

    /// PUT /api/floating-ip-pools/:poolId — full-replace of the mutable
    /// fields (gateway, site pin), matching sites' PUT semantics. The CIDR is
    /// immutable: allocated addresses were carved from it.
    @Sendable
    func updatePool(req: Request) async throws -> FloatingIPPoolResponse {
        let pool = try await findPool(req)
        try await requirePoolPermission(req, pool: pool, manage: true)
        let update = try req.content.decode(UpdateFloatingIPPoolRequest.self)

        var canonicalGateway: String?
        if let gateway = update.gateway {
            (_, canonicalGateway) = try Self.validatePoolAddressing(cidr: pool.cidr, gateway: gateway)
            // The gateway is excluded from *future* allocation only, so a new
            // gateway that matches an already-allocated address would collide
            // with a live, possibly NAT'd floating IP.
            let collisions = try await FloatingIP.query(on: req.db)
                .filter(\.$pool.$id == pool.requireID())
                .filter(\.$address == canonicalGateway!)
                .count()
            guard collisions == 0 else {
                throw Abort(
                    .conflict,
                    reason: "Gateway \(canonicalGateway!) is already allocated as a floating IP; release it first")
            }
        }
        let siteId = update.siteId
        if siteId != pool.$site.id {
            guard let site = try await Site.find(siteId, on: req.db) else {
                throw Abort(.badRequest, reason: "Site \(siteId) does not exist")
            }
            try await requireSiteManage(req, site: site)
        }
        let poolID = try pool.requireID()
        let preparedGateway = canonicalGateway
        let (committed, previousSiteID) = try await req.db.transaction { db -> (FloatingIPPool, UUID) in
            // No address may be allocated while the pool changes, because the
            // site decides which ones are free.
            try await IPAMService.lockFloatingIPPoolAllocation(poolID, on: db)
            // Lock the destination admission scope before the row: requests
            // entering that site must see each other's committed CIDRs.
            try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteId), on: db)
            let sql = try db.requireSQL()
            try await sql.raw("SELECT id FROM \(ident: FloatingIPPool.schema) WHERE id = \(bind: poolID) FOR UPDATE")
                .run()
            guard let current = try await FloatingIPPool.find(poolID, on: db) else {
                throw Abort(.notFound, reason: "Floating IP pool no longer exists")
            }
            let previousSiteID = current.$site.id
            var newAddresses = [preparedGateway].compactMap { $0 }
            if siteId != current.$site.id {
                // A load balancer pins its address to its network's site just
                // as a VM interface does, so either attachment blocks the move.
                let floatingIPs = try await FloatingIP.query(on: db)
                    .filter(\.$pool.$id == poolID)
                    .all()
                let attached =
                    floatingIPs
                    .filter { $0.$interface.id != nil || $0.$loadBalancer.id != nil }
                    .count
                guard attached == 0 else {
                    throw Abort(
                        .conflict,
                        reason:
                            "Pool has \(attached) attached floating IP(s); detach them before changing the pool's site")
                }
                try await Self.assertNoPoolOverlap(cidr: current.cidr, siteId: siteId, excluding: poolID, on: db)
                let site = try await Site.find(siteId, on: db)
                if let site { try SiteUplinkPeering.assertOutside([current.cidr], site: site) }
                if let gateway = site?.gatewayAddress,
                    floatingIPs.contains(where: { IPv4Address($0.address) == gateway })
                {
                    throw Abort(
                        .conflict,
                        reason:
                            "The pool's floating IP \(gateway) is the gateway of the site's uplink. Release it before moving the pool"
                    )
                }
                newAddresses += floatingIPs.map(\.address)
            }
            try await SiteUplinkAddressService.assertNotAssigned(newAddresses, siteID: siteId, on: db)
            current.gateway = preparedGateway
            current.$site.id = siteId
            try await current.save(on: db)
            try await NetworkAnnouncementService.assertSiteAllowsAnnouncements(siteID: siteId, on: db)
            return (current, previousSiteID)
        }

        let count = try await FloatingIP.query(on: req.db)
            .filter(\.$pool.$id == pool.requireID())
            .count()
        await req.application.agentService.syncDesiredState(of: .sites([previousSiteID, siteId]))
        return try FloatingIPPoolResponse(from: committed, allocatedCount: count)
    }

    /// DELETE /api/floating-ip-pools/:poolId
    @Sendable
    func deletePool(req: Request) async throws -> HTTPStatus {
        let pool = try await findPool(req)
        try await requirePoolPermission(req, pool: pool, manage: true)
        let poolId = try pool.requireID()

        let siteID = try await req.db.transaction { db -> UUID? in
            // The pool may have moved to another site since it was read.
            try await IPAMService.lockFloatingIPPoolAllocation(poolId, on: db)
            let allocated = try await FloatingIP.query(on: db)
                .filter(\.$pool.$id == poolId)
                .count()
            guard allocated == 0 else {
                throw Abort(.conflict, reason: "Pool has \(allocated) allocated address(es); release them first")
            }
            guard let current = try await FloatingIPPool.find(poolId, on: db) else { return nil }
            try await current.delete(on: db)
            return current.$site.id
        }
        if let siteID { await req.application.agentService.syncDesiredState(of: .sites([siteID])) }

        return .noContent
    }

    // MARK: - Floating IPs (project resources, network-style authz)

    /// GET /api/floating-ips
    /// Query params: project_id (optional),
    /// limit/offset (optional) — select the page.
    @Sendable
    func listFloatingIPs(req: Request) async throws -> PagedResponse<FloatingIPResponse> {
        let paging = try ListPaging.decode(from: req)
        let floatingIPs = try await visibleFloatingIPs(req: req)
        return paging.page(floatingIPs)
    }

    /// Every floating IP the caller may read, newest first, ready for slicing.
    func visibleFloatingIPs(req: Request) async throws -> [FloatingIPResponse] {
        let requestedProjectId = try req.uuidQuery("project_id")

        var query = try FloatingIP.query(on: req.db)
            .filter(req.metadataFilters())
            .with(\.$interface) { $0.with(\.$addresses) }
            .with(\.$loadBalancer) { $0.with(\.$logicalNetwork) }
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)

        // Project scoping runs for every caller. An admin holds no per-project
        // bindings, but every project their rows land in is still put to the
        // evaluator and the tier-1 `platform-system-admin` policy answers yes —
        // so an admin still sees every project's floating IPs, by a decision
        // that is logged and that a block can narrow.
        var visibility: ProjectVisibility?
        if let requestedProjectId {
            try await req.authorize(
                "project:read", on: IAMNode(type: .project, id: requestedProjectId),
                "You don't have access to this project")
            query = query.filter(\.$project.$id == requestedProjectId)
        } else {
            // Narrow to the projects the caller could reach, then let the
            // evaluator decide the ones that carry rows (`ProjectVisibility`).
            let resolved = try await ProjectVisibility.resolve(on: req)
            guard try await !resolved.listsNoRows(on: req) else { return [] }
            if let candidates = resolved.candidateProjectIDs {
                query = query.filter(\.$project.$id ~~ candidates)
            }
            visibility = resolved
        }

        var floatingIPs = try await query.all()
        if let visibility {
            floatingIPs = try await visibility.readableRows(
                floatingIPs, projectID: { $0.$project.id }, on: req)
        }
        return try floatingIPs.map {
            try FloatingIPResponse(
                from: $0, interface: $0.interface, loadBalancer: $0.loadBalancer)
        }
    }

    /// POST /api/floating-ips — allocate the lowest free address in a pool.
    @Sendable
    func allocateFloatingIP(req: Request) async throws -> FloatingIPResponse {
        let request = try req.content.decodeValidated(CreateFloatingIPRequest.self)

        let project = try await req.authorizedProjectForCreate(
            requested: request.projectId,
            action: "floatingip:create", resourceKind: "floating IPs", verb: "allocate")
        let projectId = try project.requireID()

        guard let pool = try await FloatingIPPool.find(request.poolId, on: req.db) else {
            throw Abort(.badRequest, reason: "Floating IP pool \(request.poolId) does not exist")
        }
        // The pool serves its owning scope only, exactly as a site serves its
        // scope's projects: a sibling OU's project must not drain addresses
        // delegated elsewhere.
        guard let poolScope = pool.organizationScope,
            try await Self.scopeContains(poolScope, project: project, on: req.db)
        else {
            throw Abort(.conflict, reason: "Pool '\(pool.name)' does not serve this project's organization scope")
        }

        let labels = try await req.authorizedInitialLabels(
            request.labels, in: IAMNode(type: .project, id: projectId), creatingWith: "floatingip:create")

        let actor = try req.requireMutationActor()
        let creatorID = req.actingUserID
        let idempotency = req.idempotencyContext
        let floatingIP: FloatingIP
        do {
            floatingIP = try await req.db.transaction { db -> FloatingIP in
                try await IdempotencyService.reserve(idempotency, actor: actor, on: db)
                let address = try await IPAMService.allocateFloatingIP(for: pool, on: db)
                let row = FloatingIP(
                    poolID: try pool.requireID(),
                    address: address,
                    projectID: projectId,
                    createdByID: creatorID)
                row.annotations = request.annotations ?? [:]
                try await row.save(labelsBy: actor, authorized: labels, on: db)
                try await IdempotencyService.completeSynchronousResponse(
                    idempotency, actor: actor, resourceKind: .floatingIP, resourceID: row.requireID(),
                    responseStatus: .ok, on: db)
                return row
            }
        } catch let error as IPAMService.IPAMError {
            throw Abort(.conflict, reason: error.localizedDescription)
        }

        req.logger.info(
            "Floating IP allocated",
            metadata: [
                "floatingIpId": .string(floatingIP.id!.uuidString),
                "address": .string(floatingIP.address),
                "pool": .string(pool.name),
            ])
        return try FloatingIPResponse(from: floatingIP)
    }

    /// GET /api/floating-ips/:floatingIpId
    @Sendable
    func getFloatingIP(req: Request) async throws -> FloatingIPResponse {
        let floatingIP = try await fetchFloatingIPWithAction(req: req, action: "floatingip:read")
        return try await Self.detailResponse(for: floatingIP, on: req.db)
    }

    static func detailResponse(for floatingIP: FloatingIP, on db: any Database) async throws -> FloatingIPResponse {
        let interface = try await loadedInterface(of: floatingIP, on: db)
        let loadBalancer = try await loadedLoadBalancer(of: floatingIP, on: db)
        return try FloatingIPResponse(
            from: floatingIP, interface: interface, loadBalancer: loadBalancer)
    }

    /// PUT /api/floating-ips/:floatingIpId — its labels and annotations, the
    /// only part of it that can change apart from what it is attached to.
    @Sendable
    func updateFloatingIP(req: Request) async throws -> FloatingIPResponse {
        let floatingIP = try await fetchFloatingIPWithAction(req: req, action: "floatingip:update")
        let request = try req.content.decodeValidated(UpdateFloatingIPRequest.self)
        let labels = try await req.authorizedMetadataChange(
            request.labels, annotations: request.annotations, to: floatingIP,
            at: IAMNode(type: .floatingIP, id: floatingIP.requireID()))
        try await floatingIP.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)
        return try FloatingIPResponse(
            from: floatingIP, interface: try await Self.loadedInterface(of: floatingIP, on: req.db),
            loadBalancer: try await Self.loadedLoadBalancer(of: floatingIP, on: req.db))
    }

    /// DELETE /api/floating-ips/:floatingIpId — release the address back to
    /// the pool. Refused while attached: releasing a live address would tear
    /// down its NAT as a side effect; detaching first makes that explicit.
    @Sendable
    func releaseFloatingIP(req: Request) async throws -> HTTPStatus {
        let floatingIP = try await fetchFloatingIPWithAction(req: req, action: "floatingip:release")
        let floatingIpId = try floatingIP.requireID()
        let projectID = floatingIP.$project.id

        try await DatabaseTransactionRetry.run(on: req.db) { db in
            let current = try await Self.lockedFloatingIP(floatingIpId, projectID: projectID, on: db)
            guard current.$interface.id == nil, current.$loadBalancer.id == nil else {
                throw Abort(.conflict, reason: "Floating IP is attached; detach it first")
            }
            try await current.delete(on: db)
            try await RoleBindingService.revokeAll(nodeType: .floatingIP, nodeID: floatingIpId, on: db)
        }
        return .noContent
    }

    /// POST /api/floating-ips/:floatingIpId/attach
    @Sendable
    func attachFloatingIP(req: Request) async throws -> FloatingIPResponse {
        let floatingIP = try await fetchFloatingIPWithAction(req: req, action: "floatingip:attach")
        let request = try req.content.decode(AttachFloatingIPRequest.self)

        guard (request.vmId != nil) != (request.loadBalancerId != nil) else {
            throw Abort(
                .badRequest,
                reason: "Specify exactly one attachment target: vmId or loadBalancerId")
        }
        if let loadBalancerID = request.loadBalancerId {
            guard request.interfaceId == nil else {
                throw Abort(.badRequest, reason: "interfaceId is only valid with vmId")
            }
            return try await attach(
                floatingIP: floatingIP, toLoadBalancer: loadBalancerID, req: req)
        }
        guard let vmID = request.vmId else {
            throw Abort(.badRequest, reason: "vmId is required for a VM attachment")
        }

        // Owning the floating IP is not enough: attaching changes the *VM's*
        // inbound exposure and outbound SNAT, so the caller needs update on
        // the VM too (the volume-attach rule). An unreachable VM is answered as
        // absent whether it is missing or merely forbidden — see `reachableVM`
        // (issue #881).
        let vm = try await req.reachableVM(vmID, action: "vm:update")
        // After the VM check, never before: a containment refusal handed to a
        // caller who can't touch the VM would tell them it exists in another
        // project (issue #777).
        try ProjectContainment.require(
            "VM", in: vm.$project.id,
            sameProjectAs: "the floating IP", in: floatingIP.$project.id)

        let floatingIpId = try floatingIP.requireID()
        let projectID = floatingIP.$project.id
        let offlineGrace = req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds)
        let committed: (FloatingIPResponse, Bool, networkID: UUID)
        do {
            committed = try await DatabaseTransactionRetry.run(on: req.db) { db in
                let current = try await Self.lockedFloatingIP(floatingIpId, projectID: projectID, on: db)
                guard let currentVM = try await VM.find(vmID, on: db) else {
                    throw Abort(.notFound, reason: "VM not found")
                }
                try ProjectContainment.require(
                    "VM", in: currentVM.$project.id,
                    sameProjectAs: "the floating IP", in: current.$project.id)

                let interfaces = try await VMNetworkInterface.query(on: db)
                    .filter(\.$vm.$id == vmID)
                    .with(\.$addresses)
                    // The response reports the NIC's network by name as well as id.
                    .with(\.$logicalNetwork)
                    .sort(\.$orderIndex)
                    .all()
                let interface: VMNetworkInterface
                if let interfaceId = request.interfaceId {
                    guard let match = interfaces.first(where: { $0.id == interfaceId }) else {
                        throw Abort(.badRequest, reason: "Interface \(interfaceId) does not belong to VM \(vmID)")
                    }
                    interface = match
                } else {
                    guard let first = interfaces.first else {
                        throw Abort(.conflict, reason: "VM has no network interfaces")
                    }
                    interface = first
                }
                let interfaceId = try interface.requireID()

                if current.$loadBalancer.id != nil {
                    throw Abort(.conflict, reason: "Floating IP is already attached; detach it first")
                }
                if let currentId = current.$interface.id {
                    guard currentId == interfaceId else {
                        throw Abort(.conflict, reason: "Floating IP is already attached; detach it first")
                    }
                    return (
                        try FloatingIPResponse(from: current, interface: interface), false, interface.$logicalNetwork.id
                    )
                }

                // Network edits share the project admission lock, so the
                // egress check sees the current committed network state.
                guard interface.ipv4Address != nil else {
                    throw Abort(.conflict, reason: "Interface has no IPv4 address to NAT to")
                }
                guard let network = try await LogicalNetwork.find(interface.$logicalNetwork.id, on: db) else {
                    throw Abort(.conflict, reason: "Interface's network no longer exists")
                }
                guard network.externalAccess else {
                    throw Abort(
                        .conflict,
                        reason: "Network '\(network.name)' has no external access; floating IPs need an egress network")
                }
                // A site-pinned pool only answers for its own site's OVN deployment.
                let pool = try await current.$pool.get(on: db)
                if network.$site.id != pool.$site.id {
                    throw Abort(
                        .conflict,
                        reason: "Pool '\(pool.name)' is pinned to a different site than network '\(network.name)'")
                }
                // Refuse unplaced VMs: no agent would realize the NAT.
                _ = try await Self.requireNATRealizingAgent(for: currentVM, offlineGrace: offlineGrace, on: db)

                // Check under admission; the partial unique index is still
                // the final authority for the one-floating-IP-per-NIC rule.
                let existingOnNIC = try await FloatingIP.query(on: db)
                    .filter(\.$interface.$id == interfaceId)
                    .count()
                guard existingOnNIC == 0 else {
                    throw Abort(.conflict, reason: "Interface already has a floating IP attached")
                }

                current.$interface.id = interfaceId
                try await current.save(on: db)
                try await DesiredStateGenerationWriter.advanceOrThrow(
                    schema: LogicalNetwork.schema, id: try network.requireID(), resource: "Network", on: db)
                return (try FloatingIPResponse(from: current, interface: interface), true, interface.$logicalNetwork.id)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Interface already has a floating IP attached")
        }

        let (response, changed, networkID) = committed
        if changed {
            // Ring for the committed NAT desired state; a lost
            // doorbell is caught by unconditional refetches.
            await req.application.agentService.syncDesiredState(of: .networkControllers(ofNetworks: [networkID]))
            req.logger.info(
                "Floating IP attached",
                metadata: [
                    "floatingIpId": .string(response.id.uuidString),
                    "address": .string(response.address),
                    "strato.vm.id": .string(vmID.uuidString),
                    "interfaceId": .string(response.interfaceId?.uuidString ?? ""),
                ])
        }
        return response
    }

    /// POST /api/floating-ips/:floatingIpId/detach
    @Sendable
    func detachFloatingIP(req: Request) async throws -> FloatingIPResponse {
        let floatingIP = try await fetchFloatingIPWithAction(req: req, action: "floatingip:detach")
        let floatingIpId = try floatingIP.requireID()
        let projectID = floatingIP.$project.id
        let (response, changed, networkID) = try await DatabaseTransactionRetry.run(on: req.db) {
            db -> (FloatingIPResponse, Bool, UUID?) in
            let current = try await Self.lockedFloatingIP(floatingIpId, projectID: projectID, on: db)
            guard current.$interface.id != nil || current.$loadBalancer.id != nil else {
                return (try FloatingIPResponse(from: current), false, nil)
            }
            let interface = try await Self.loadedInterface(of: current, on: db)
            let loadBalancer = try await Self.loadedLoadBalancer(of: current, on: db)

            current.$interface.id = nil
            current.$loadBalancer.id = nil
            try await current.save(on: db)
            // The former network's generation advances with the detach so
            // an older generation cannot replay the removed NAT rule.
            let networkID = interface?.$logicalNetwork.id ?? loadBalancer?.$logicalNetwork.id
            if let networkID {
                try await DesiredStateGenerationWriter.advanceOrThrow(
                    schema: LogicalNetwork.schema, id: networkID, resource: "Network", on: db)
            }
            return (try FloatingIPResponse(from: current), true, networkID)
        }

        if changed, let networkID {
            await req.application.agentService.syncDesiredState(of: .networkControllers(ofNetworks: [networkID]))

            req.logger.info(
                "Floating IP detached",
                metadata: [
                    "floatingIpId": .string(response.id.uuidString),
                    "address": .string(response.address),
                ])
        }
        return response
    }

    // MARK: - Helpers

    private func attach(
        floatingIP: FloatingIP,
        toLoadBalancer loadBalancerID: UUID,
        req: Request
    ) async throws -> FloatingIPResponse {
        let loadBalancer = try await req.authorizedLoadBalancer(
            loadBalancerID, action: "loadbalancer:update")
        try ProjectContainment.require(
            "Load balancer", in: loadBalancer.$project.id,
            sameProjectAs: "the floating IP", in: floatingIP.$project.id)

        let floatingIpId = try floatingIP.requireID()
        let projectID = floatingIP.$project.id
        let offlineGrace = req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds)
        let committed: (FloatingIPResponse, Bool, networkID: UUID)
        do {
            committed = try await DatabaseTransactionRetry.run(on: req.db) { db in
                let current = try await Self.lockedFloatingIP(floatingIpId, projectID: projectID, on: db)
                guard let currentLoadBalancer = try await LoadBalancer.find(loadBalancerID, on: db) else {
                    throw Abort(.notFound, reason: "Load balancer not found")
                }
                try ProjectContainment.require(
                    "Load balancer", in: currentLoadBalancer.$project.id,
                    sameProjectAs: "the floating IP", in: current.$project.id)

                if current.$interface.id != nil {
                    throw Abort(.conflict, reason: "Floating IP is already attached; detach it first")
                }
                if let currentID = current.$loadBalancer.id {
                    guard currentID == loadBalancerID else {
                        throw Abort(.conflict, reason: "Floating IP is already attached; detach it first")
                    }
                    let loaded = try await Self.loadedLoadBalancer(of: current, on: db)
                    return (
                        try FloatingIPResponse(from: current, loadBalancer: loaded), false,
                        currentLoadBalancer.$logicalNetwork.id
                    )
                }

                // The project lock also serializes load-balancer deletion and
                // network edits before this read of the target's egress state.
                guard
                    let network = try await LogicalNetwork.find(
                        currentLoadBalancer.$logicalNetwork.id, on: db)
                else {
                    throw Abort(.conflict, reason: "Load balancer's network no longer exists")
                }
                guard network.externalAccess else {
                    throw Abort(
                        .conflict,
                        reason: "Network '\(network.name)' has no external access; floating IPs need an egress network")
                }
                let pool = try await current.$pool.get(on: db)
                guard network.$site.id == pool.$site.id else {
                    throw Abort(
                        .conflict,
                        reason: "Pool '\(pool.name)' is pinned to a different site than network '\(network.name)'")
                }
                guard let site = try await Site.find(network.$site.id, on: db) else {
                    throw Abort(.conflict, reason: "Load balancer's network site no longer exists")
                }
                if let refusal = SiteNetworkAuthority.refusal(
                    try await SiteNetworkAuthority.resolve(
                        forSite: site, offlineGrace: offlineGrace, on: db),
                    consequence: "nothing would realize the load balancer's external address")
                {
                    throw refusal
                }

                let existing = try await FloatingIP.query(on: db)
                    .filter(\.$loadBalancer.$id == loadBalancerID)
                    .count()
                guard existing == 0 else {
                    throw Abort(.conflict, reason: "Load balancer already has a floating IP attached")
                }

                current.$loadBalancer.id = loadBalancerID
                try await current.save(on: db)
                try await DesiredStateGenerationWriter.advanceOrThrow(
                    schema: LogicalNetwork.schema, id: try network.requireID(), resource: "Network", on: db)
                let loaded = try await Self.loadedLoadBalancer(of: current, on: db)
                return (
                    try FloatingIPResponse(from: current, loadBalancer: loaded), true,
                    currentLoadBalancer.$logicalNetwork.id
                )
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Load balancer already has a floating IP attached")
        }

        let (response, changed, networkID) = committed
        if changed {
            await req.application.agentService.syncDesiredState(of: .networkControllers(ofNetworks: [networkID]))
        }
        return response
    }

    /// Authorize with the request snapshot, but serialize all attachment
    /// decisions on a fresh row inside the transaction. Take project network
    /// admission first, matching network updates and load-balancer deletion,
    /// so a concurrent egress change cannot slip between check and save.
    private static func lockedFloatingIP(_ id: UUID, projectID: UUID, on db: any Database) async throws -> FloatingIP {
        try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
        let sql = try db.requireSQL()
        try await sql.raw("SELECT id FROM \(ident: FloatingIP.schema) WHERE id = \(bind: id) FOR UPDATE").run()
        guard let current = try await FloatingIP.find(id, on: db) else {
            throw Abort(.notFound, reason: "Floating IP not found")
        }
        return current
    }

    /// Whether a pool's owning scope contains a project (same containment rule
    /// as sites serving projects).
    static func scopeContains(_ scope: OrganizationScope, project: Project, on db: Database) async throws -> Bool {
        let projectScope: OrganizationScope
        if let orgID = project.$organization.id {
            projectScope = .organization(orgID)
        } else if let ouID = project.$organizationalUnit.id {
            projectScope = .organizationalUnit(ouID)
        } else {
            return false
        }
        return try await scope.contains(projectScope, on: db)
    }

    /// Rejects a pool CIDR that overlaps another pool's within the same
    /// answering scope. Allocation only deduplicates within one pool, so two
    /// overlapping pools that one OVN deployment answers for could both hand
    /// out the same external address. Pools pinned to *different* sites are
    /// separate fabrics and may overlap. Every pool has a required site.
    static func assertNoPoolOverlap(
        cidr: String, siteId: UUID, excluding poolId: UUID?, on db: Database
    ) async throws {
        let others = try await FloatingIPPool.query(on: db).filter(\.$site.$id == siteId).all()
        for other in others where other.id != poolId {
            if NetworkController.subnetsOverlap(cidr, other.cidr) {
                throw Abort(
                    .conflict,
                    reason: "Pool CIDR \(cidr) overlaps pool '\(other.name)' (\(other.cidr)) in the same scope")
            }
        }
    }

    /// Validates the pool CIDR (allocatable prefix range) and that the
    /// optional gateway is a valid address inside it. Returns canonical forms.
    static func validatePoolAddressing(cidr: String, gateway: String?) throws -> (String, String?) {
        guard let parsed = IPv4CIDR(cidr),
            IPAMService.allocatablePrefixRange.contains(parsed.prefix)
        else {
            throw Abort(
                .badRequest,
                reason:
                    "Pool CIDR must be IPv4 with a /\(IPAMService.allocatablePrefixRange.lowerBound)–/\(IPAMService.allocatablePrefixRange.upperBound) prefix"
            )
        }
        let canonical = "\(parsed.networkAddress)/\(parsed.prefix)"
        guard let gateway else { return (canonical, nil) }
        guard let gatewayIP = IPv4Address(gateway), parsed.contains(gatewayIP) else {
            throw Abort(.badRequest, reason: "Pool gateway must be an IPv4 address inside \(canonical)")
        }
        return (canonical, gatewayIP.description)
    }

    /// The site's network controller whose reconciler would realize NAT for
    /// the VM. Throws 409 in every state where
    /// *nothing* would realize the NAT rule, so an attach can never persist
    /// an address the sync path won't back:
    /// - the VM is unplaced (the scheduler has no floating-IP capability
    ///   requirement, so a later placement could land on a too-old agent);
    /// - the site has no designated network controller (assembly then sends
    ///   *no* agent the network state);
    /// - the site's controller is offline past the grace window, or came back
    ///   unable to author topology (issue #833).
    static func requireNATRealizingAgent(
        for vm: VM,
        offlineGrace: TimeInterval = SiteNetworkAuthority.controllerOfflineGrace,
        on db: Database
    ) async throws -> Agent {
        guard let hypervisorId = vm.hypervisorId,
            let agentUUID = UUID(uuidString: hypervisorId),
            let agent = try await Agent.find(agentUUID, on: db)
        else {
            throw Abort(
                .conflict,
                reason: "VM is not placed on an agent yet; attach the floating IP after it is scheduled")
        }
        let authority = try await SiteNetworkAuthority.resolve(
            forAgent: agent, offlineGrace: offlineGrace, on: db)
        if let refusal = SiteNetworkAuthority.refusal(
            authority, host: agent, consequence: "nothing would realize the NAT rule")
        {
            throw refusal
        }
        switch authority {
        case .controller(let controller):
            return controller
        case .controllerUnavailable(_, let controller, _):
            // Only reachable through `refusal`'s host exemption — the hosting
            // agent *is* the unavailable controller, and it is still the agent
            // that realizes this NAT once it comes back.
            return controller
        case .unassigned(let site):
            // Already refused above — restated rather than force-unwrapped so
            // the switch stays exhaustive without a fatal path.
            throw SiteNetworkAuthority.missingControllerAbort(
                site: site, consequence: "nothing would realize the NAT rule")
        }
    }

    private func fetchFloatingIPWithAction(req: Request, action: String) async throws -> FloatingIP {
        let floatingIpId = try req.requireUUIDParameter("floatingIpId", reason: "Invalid floating IP ID")
        return try await req.authorizedResource(
            floatingIpId, as: FloatingIP.self, nodeType: .floatingIP, action: action,
            notFoundReason: "Floating IP not found")
    }

    /// The floating IP's attached interface with addresses eager-loaded, nil
    /// while unattached.
    private static func loadedInterface(of floatingIP: FloatingIP, on db: Database) async throws -> VMNetworkInterface?
    {
        guard let interfaceId = floatingIP.$interface.id else { return nil }
        return try await VMNetworkInterface.query(on: db)
            .filter(\.$id == interfaceId)
            .with(\.$addresses)
            // The response reports the NIC's network by name as well as id.
            .with(\.$logicalNetwork)
            .first()
    }

    /// The floating IP's attached load balancer with its display network, nil
    /// while the address is not attached to an LB.
    private static func loadedLoadBalancer(of floatingIP: FloatingIP, on db: Database) async throws -> LoadBalancer? {
        guard let loadBalancerID = floatingIP.$loadBalancer.id else { return nil }
        return try await LoadBalancer.query(on: db)
            .filter(\.$id == loadBalancerID)
            .with(\.$logicalNetwork)
            .first()
    }
}
