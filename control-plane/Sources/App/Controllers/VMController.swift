import Fluent
import Foundation
import NIOConcurrencyHelpers
import SQLKit
import Vapor
import StratoShared

struct CreateVMNetworkInterfaceRequest: Content {
    let networkId: UUID?
    let networkName: String?
    let securityGroupIds: [UUID]?
    let mtu: Int?

    func validate(path: String) throws {
        guard (networkId == nil) != (networkName == nil) else {
            throw Abort(.badRequest, reason: "\(path) must specify exactly one of 'networkId' or 'networkName'")
        }
        try Validate.list(
            securityGroupIds, "\(path).securityGroupIds", max: SecurityGroup.maxGroupsPerNIC)
        if let mtu, !(68...65_535).contains(mtu) {
            throw Abort(.badRequest, reason: "\(path).mtu must be between 68 and 65535")
        }
    }
}

/// The mutable portion of a VM's guest-visible instance metadata (STR-66).
///
/// Omission leaves a field alone; an empty map/list clears it. Explicit JSON
/// `null` also decodes as omission, so callers that want to remove every
/// annotation or key must send `{}` or `[]` respectively.
struct PatchVMMetadataRequest: Content, ValidatedRequestBody {
    static let maxAuthorizedKeys = 64

    var annotations: [String: String]?
    /// The former name of `annotations`, for clients from before STR-465.
    var tags: [String: String]?
    var sshAuthorizedKeys: [String]?

    mutating func validate() throws {
        try Validate.labels(annotations, "annotations")
        try Validate.labels(tags, "tags")
        guard annotations == nil || tags == nil else {
            throw Abort(.badRequest, reason: "'tags' is the former name of 'annotations'. Send only 'annotations'.")
        }
        annotations = annotations ?? tags

        try Validate.stringList(
            sshAuthorizedKeys, "sshAuthorizedKeys", maxEntries: Self.maxAuthorizedKeys)
        if let requested = sshAuthorizedKeys {
            sshAuthorizedKeys = try requested.compactMap {
                try Validate.sshPublicKey($0, "sshAuthorizedKeys")
            }
        }
    }
}

struct VMRunCommandRequest: Content, ValidatedRequestBody {
    var command: [String]
    var env: [String: String]?
    var workingDir: String?

    mutating func validate() throws {
        try Validate.guestCommand(command: command, env: env, workingDir: workingDir)
        // Recorded commands start without a terminal, over the same exec frame.
        try Validate.guestExecFrame(
            command: command, env: env, workingDir: workingDir, tty: false, rows: nil, cols: nil)
    }
}

struct VMController: RouteCollection {
    static func resolvedMetadataSource(
        _ requested: MetadataSource?, for hypervisor: HypervisorType,
        architecture: CPUArchitecture
    ) -> MetadataSource {
        if let requested {
            return requested
        }
        return hypervisor == .qemu && architecture == .x86_64 ? .imds : .iso
    }

    struct VMProjectGrantResponse: Content {
        let grant: ProjectMemberController.ProjectWorkloadGrantResponse?
    }

    /// Validates caller-supplied cloud-init user data: bounded in size and
    /// starting with a header cloud-init actually dispatches on — a payload
    /// without one (say, a script missing its shebang) would be silently
    /// ignored in the guest, so rejecting it here turns a hard-to-debug boot
    /// no-op into an immediate 400. Empty/whitespace-only input normalizes to
    /// nil; valid input is returned verbatim (the leading bytes ARE the format
    /// header, so no trimming).
    static func validatedUserData(_ userData: String?) throws -> String? {
        guard let userData, !userData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard userData.utf8.count <= CloudInitUserDataFormat.maxBytes else {
            throw Abort(
                .badRequest,
                reason: "'userData' exceeds \(CloudInitUserDataFormat.maxBytes / 1024) KiB")
        }
        guard CloudInitUserDataFormat.detect(userData) != nil else {
            throw Abort(
                .badRequest,
                reason: "'userData' must start with a cloud-init header: #cloud-config, #! (shell script), "
                    + "#include, #cloud-boothook, #part-handler, '## template: jinja', or a MIME document"
            )
        }
        return userData
    }

    func boot(routes: any RoutesBuilder) throws {
        // Not below /api/vms, where the second segment is always a VM.
        routes.get("api", "vm-cpu-types", use: cpuTypes)
        let vms = routes.grouped("api", "vms")
        vms.get(use: index)
        vms.post(use: create).supportsIdempotency()
        vms.group(":vmID") { vm in
            vm.get(use: show)
            vm.grouped(DeprecatedEndpointMiddleware()).get("project-grant", use: projectGrant)
            vm.get("guest-config", use: guestConfiguration)
            vm.on(.PUT, "guest-config", body: .collect(maxSize: "8mb"), use: replaceGuestConfiguration)
                .supportsIdempotency()
            vm.put(use: update).supportsIdempotency()
            vm.patch(use: patchMetadata)
            vm.put("certificate-issuance", use: setCertificateIssuance)
            vm.delete(use: delete).supportsIdempotency()
            vm.post("start", use: start).supportsIdempotency()
            vm.post("retry-placement", use: retryPlacement).supportsIdempotency()
            vm.post("stop", use: stop).supportsIdempotency()
            vm.post("restart", use: restart).supportsIdempotency()
            vm.post("pause", use: pause).supportsIdempotency()
            vm.post("resume", use: resume).supportsIdempotency()
            vm.post("migrate", use: migrate)
            vm.get("migrations", use: listMigrations)
            vm.get("migrations", ":migrationID", use: showMigration)
            vm.post("migrations", ":migrationID", "cancel", use: cancelMigration)
            vm.get("status", use: status)
            vm.get("operations", use: listOperations)
            vm.post("exec", use: exec)
            vm.get("exec-sessions", use: liveExecSessions)
            vm.post("exec-sessions", ":sessionID", "terminate", use: terminateExecSession)
            vm.group("actions") { actions in
                actions.post("run", use: runCommand).supportsIdempotency()
            }
            vm.get("interfaces", use: listInterfaces)
            vm.post("interfaces", use: attachInterface).supportsIdempotency()
            vm.group("interfaces", ":interfaceID") { interface in
                interface.delete(use: detachInterface).supportsIdempotency()
                interface.post("retry", use: retryInterfaceMutation).supportsIdempotency()
            }
            // Full-VM checkpoints (issue #564); handlers live in
            // VMSnapshotController.swift.
            vm.post("snapshots", use: createSnapshot).supportsIdempotency()
            vm.get("snapshots", use: listSnapshots)
            vm.group("snapshots", ":snapshotID") { snapshot in
                snapshot.put(use: updateSnapshot)
                snapshot.delete(use: deleteSnapshot).supportsIdempotency()
                snapshot.post("restore", use: restoreSnapshot).supportsIdempotency()
            }
        }
    }

    func listOperations(req: Request) async throws -> [OperationResponse] {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")
        let vmID = try vm.requireID()

        let limit = try req.intQuery("limit", default: 20, in: 1...100)

        return try await OperationFacade.history(
            resourceKind: .virtualMachine, resourceID: vmID, limit: limit, on: req.db)
    }

    func listInterfaces(req: Request) async throws -> [NetworkInterfaceResponse] {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")
        try await Self.loadInterfaces(for: vm, on: req.db)
        return vm.networkInterfaces.inDeviceOrder.map { NetworkInterfaceResponse(from: $0, vm: vm) }
    }

    func attachInterface(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:update")
        guard vm.hypervisorType == .qemu else {
            throw Abort(.conflict, reason: "Post-create network-interface changes are supported only for QEMU VMs")
        }
        let request = try req.content.decode(CreateVMNetworkInterfaceRequest.self)
        try request.validate(path: "interface")
        let projectID = vm.$project.id
        let vmID = try vm.requireID()
        let requestedGroups = try await SecurityGroupService.resolveRequestedGroupIDs(
            request.securityGroupIds, projectID: projectID, on: req.db)

        let accepted = try await DatabaseTransactionRetry.retrying(
            on: req.db, uniqueConstraints: DatabaseTransactionRetry.ipamConstraints
        ) {
            try await req.resourceMutation.accept(
                .attach, on: vm, actor: actor, dispatch: .stateSync,
                on: req.db, app: req.application
            ) { @Sendable db in
                let agent = try await Self.requirePlacedAgentForNetworkHotplug(vm, on: db)
                let existing = try await VMNetworkInterface.query(on: db)
                    .filter(\.$vm.$id == vmID)
                    .all()
                guard existing.count < VMNetworkInterface.maxInterfacesPerVM else {
                    throw Abort(
                        .conflict,
                        reason: "A VM may retain at most \(VMNetworkInterface.maxInterfacesPerVM) network interfaces")
                }
                let used = Set(existing.map(\.orderIndex))
                guard let orderIndex = (0..<VMNetworkInterface.maxInterfacesPerVM).first(where: { !used.contains($0) })
                else {
                    throw Abort(.conflict, reason: "No free VM network-interface slot is available")
                }

                let network = try await LogicalNetworkService.resolveForWorkloadCreate(
                    requestedID: request.networkId,
                    requestedName: request.networkName,
                    projectID: projectID,
                    on: db)
                try Self.requireDHCPNetworkForHotplug(network)
                if agent.$site.id != network.$site.id {
                    throw Abort(
                        .conflict,
                        reason: "This network is pinned to a different site than the VM's agent")
                }
                if try await IPv6OnlyNetworkSupport.unusableHosts(
                    forNetworkIDs: [network.requireID()], on: db
                ).contains(where: { $0.id == agent.id }) {
                    throw Abort(
                        .conflict,
                        reason: IPv6OnlyNetworkSupport.reason([agent.name], consequence: "Update the agent"))
                }
                if let mtu = request.mtu, network.subnet6 != nil, mtu < 1_280 {
                    throw Abort(.badRequest, reason: "interface.mtu must be at least 1280 on an IPv6 network")
                }
                let networkID = try network.requireID()
                if let hostname = vm.hostname {
                    let zones = try await DNSZoneService.registrationZones(networkIDs: [networkID], on: db)
                    _ = try await DNSZoneService.validatedExplicitHostname(
                        hostname, forVM: vmID, in: zones, on: db)
                }

                // `ResourceMutation.accept` holds the VM row lock and advances
                // the generation atomically after this closure. Its next value
                // is therefore stable here and is the generation at which the
                // agent must report this interface as applied.
                let targetGeneration = vm.generation + 1
                let interfaceID = UUID()
                let macAddress = try await MACAllocator.allocate(
                    for: .vmInterface, ownerID: interfaceID, on: db)
                let interface = VMNetworkInterface(
                    id: interfaceID,
                    vmID: vmID,
                    logicalNetworkID: networkID,
                    macAddress: macAddress.description,
                    mtu: request.mtu,
                    deviceName: "net\(orderIndex)",
                    orderIndex: orderIndex)
                interface.attachGeneration = targetGeneration
                // Before the insert, whose foreign key locks the network's row:
                // a network update takes these two locks in this order.
                try await IPAMService.lockNetworkAllocations([networkID], on: db)
                try await interface.save(on: db)

                let groupIDs: [UUID]
                if requestedGroups.isEmpty {
                    let defaultGroup = try await SecurityGroupService.ensureDefaultGroup(
                        projectID: projectID, on: db)
                    groupIDs = [try defaultGroup.requireID()]
                } else {
                    groupIDs = requestedGroups
                }
                for groupID in groupIDs {
                    try await VMInterfaceSecurityGroup(
                        interfaceID: interfaceID, securityGroupID: groupID
                    ).save(on: db)
                }

                if let allocation = try await IPAMService.allocateIP(for: network, on: db) {
                    try await VMInterfaceAddress(
                        interfaceID: interfaceID,
                        logicalNetworkID: networkID,
                        family: .ipv4,
                        address: allocation.ipAddress,
                        prefixLength: allocation.prefixLength,
                        gateway: allocation.gateway
                    ).save(on: db)
                }
                if let allocation6 = try await IPAMService.allocateIPv6(
                    for: network, mtu: request.mtu, on: db)
                {
                    try await VMInterfaceAddress(
                        interfaceID: interfaceID,
                        logicalNetworkID: networkID,
                        family: .ipv6,
                        address: allocation6.ipAddress,
                        prefixLength: allocation6.prefixLength,
                        gateway: allocation6.gateway
                    ).save(on: db)
                }
            }
        }
        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    func detachInterface(req: Request) async throws -> Response {
        try await mutateInterface(req: req, requestedKind: .detach)
    }

    func retryInterfaceMutation(req: Request) async throws -> Response {
        try await mutateInterface(req: req, requestedKind: nil)
    }

    private func mutateInterface(req: Request, requestedKind: VMOperationKind?) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:update")
        guard vm.hypervisorType == .qemu else {
            throw Abort(.conflict, reason: "Post-create network-interface changes are supported only for QEMU VMs")
        }
        let interfaceID = try req.requireUUIDParameter("interfaceID", reason: "Invalid interface ID")
        let vmID = try vm.requireID()
        guard
            let initial = try await VMNetworkInterface.query(on: req.db)
                .filter(\.$id == interfaceID)
                .filter(\.$vm.$id == vmID)
                .first()
        else {
            throw Abort(.notFound, reason: "Network interface not found")
        }

        let kind: VMOperationKind
        if let requestedKind {
            kind = requestedKind
        } else if let failedGeneration = vm.failedGeneration,
            initial.detachGeneration == failedGeneration
        {
            kind = .detach
        } else if let failedGeneration = vm.failedGeneration,
            initial.attachGeneration == failedGeneration
        {
            kind = .attach
        } else {
            throw Abort(.conflict, reason: "This network interface has no failed mutation to retry")
        }

        let accepted = try await req.resourceMutation.accept(
            kind, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            _ = try await Self.requirePlacedAgentForNetworkHotplug(vm, on: db)
            guard
                let interface = try await VMNetworkInterface.query(on: db)
                    .filter(\.$id == interfaceID)
                    .filter(\.$vm.$id == vmID)
                    .first()
            else {
                throw Abort(.notFound, reason: "Network interface no longer exists")
            }
            // A retry answers the failure it was sent for. An identical request
            // may have answered it already.
            guard
                requestedKind != nil
                    || (interface.attachGeneration == initial.attachGeneration
                        && interface.detachGeneration == initial.detachGeneration)
            else {
                throw Abort(.conflict, reason: "This network interface has no failed mutation to retry")
            }
            if kind == .attach {
                guard interface.detachGeneration == nil else {
                    throw Abort(.conflict, reason: "A detaching interface cannot be retried as an attach")
                }
                try await Self.requireDHCPNetworkForHotplug(
                    interface.$logicalNetwork.get(on: db))
            }
            // The row is locked by `ResourceMutation.accept`; its atomic
            // generation advance immediately after this closure will produce
            // this exact value.
            let targetGeneration = vm.generation + 1
            if kind == .detach {
                interface.detachGeneration = targetGeneration
            } else {
                interface.attachGeneration = targetGeneration
            }
            try await interface.save(on: db)
        }
        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    /// GET /api/vms
    /// Query params: organization_id (optional) — narrows to one org's hierarchy;
    /// limit (optional) — the page size; and either offset (optional) for the
    /// legacy offset page, or cursor for the bounded continuation (STR-346).
    ///
    /// Both modes narrow the candidates before authorization: an ordinary user
    /// only ever has the VMs under their own grants decided
    /// (`ProjectVisibility.leafCandidates`), so a list without
    /// `organization_id` is not a whole-deployment scan for them.
    ///
    /// **Offset mode** (no `cursor`): authorizes every candidate so `total`
    /// can count exactly what the caller may read, then slices. Kept for
    /// clients that page by offset; its work grows with the caller's reach.
    ///
    /// **Cursor mode** (`cursor`, empty for the first page): walks candidates
    /// newest first and authorizes at most `ListPaging.cursorScanBudget`
    /// of them per request, stopping once `limit` readable VMs are found. The
    /// page carries `nextCursor`, the position after the last candidate it
    /// examined, until the walk is done. A page can hold fewer than `limit`
    /// VMs, even none, while `nextCursor` is still set: the caller's readable
    /// VMs were sparse in that stretch. There is no `total`: counting would
    /// mean authorizing everything, which is the work this mode bounds.
    func index(req: Request) async throws -> VMListPage {
        let limit = try ListPaging.decodeLimit(from: req)
        // Any authenticated principal — a user, or a service account /
        // workload authenticated by JWT-SVID (issue #495). Which VMs it may
        // actually see is `canFilter`'s answer below, not this guard's.
        _ = try req.requireActingPrincipal()

        let filters = try req.metadataFilters()
        let scope = try await Self.candidateScope(on: req)
        // A caller with no candidates gets an empty page. Asking about no rows
        // records that the list was scoped, which the middleware asserts.
        if scope == .none { _ = try await req.canFilter("vm:read", on: []) }
        if let rawCursor = req.query[String.self, at: "cursor"] {
            let cursor = try rawCursor.isEmpty ? nil : ListCursor(decoding: rawCursor)
            return try await Self.cursorPage(after: cursor, limit: limit, scope: scope, matching: filters, on: req)
        }
        let paging = try ListPaging.decode(from: req)
        return try await Self.offsetPage(paging, scope: scope, matching: filters, on: req)
    }

    /// The VMs a list may consider before authorization: the organization
    /// filter intersected with the caller's candidate set.
    enum CandidateScope: Equatable {
        /// Nothing can match; skip the query.
        case none
        /// VMs in these projects, or with these ids.
        case bounded(projectIDs: [UUID], vmIDs: [UUID])
        case unbounded
    }

    static func candidateScope(on req: Request) async throws -> CandidateScope {
        // A VM reaches its organization through its project, so narrowing by org
        // means narrowing to that org's projects. An org with no projects
        // matches no VMs.
        var orgProjects: Set<UUID>?
        if let orgFilter = try await OrganizationAccessService.organizationListFilter(on: req) {
            let projectIDs = try await orgFilter.projectIDs(on: req.db)
            if projectIDs.isEmpty { return .none }
            orgProjects = Set(projectIDs)
        }
        guard
            let candidates = try await ProjectVisibility.leafCandidates(
                action: "vm:read", leafType: .virtualMachine, on: req)
        else {
            return orgProjects.map { .bounded(projectIDs: Array($0), vmIDs: []) } ?? .unbounded
        }
        if candidates.isEmpty { return .none }

        guard let orgProjects else {
            return .bounded(projectIDs: candidates.projectIDs, vmIDs: candidates.leafIDs)
        }
        // Inside one organization: the caller's projects there, plus VMs bound
        // to them directly, kept to that organization's projects.
        let projects = orgProjects.intersection(candidates.projectIDs)
        var directVMs: [UUID] = []
        if !candidates.leafIDs.isEmpty {
            directVMs = try await VM.query(on: req.db)
                .filter(\.$id ~~ candidates.leafIDs)
                .filter(\.$project.$id ~~ Array(orgProjects))
                .all(\.$id)
                .compactMap { $0 }
        }
        if projects.isEmpty && directVMs.isEmpty { return .none }
        return .bounded(projectIDs: Array(projects), vmIDs: directVMs)
    }

    /// Offset mode: the whole candidate set is authorized so `total` is exact.
    private static func offsetPage(
        _ paging: ListPaging, scope: CandidateScope, matching filters: [MetadataFilter], on req: Request
    ) async throws -> VMListPage {
        var query = try VM.query(on: req.db)
            .filter(filters)
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
        switch scope {
        case .none:
            return VMListPage(items: [], total: 0, limit: paging.limit, offset: paging.offset)
        case .unbounded:
            break
        case .bounded(let projectIDs, let vmIDs):
            query = query.group(.or) { anyCandidate in
                if !projectIDs.isEmpty { anyCandidate.filter(\.$project.$id ~~ projectIDs) }
                if !vmIDs.isEmpty { anyCandidate.filter(\.$id ~~ vmIDs) }
            }
        }

        // Authorization still precedes slicing, so totals and full pages retain
        // Cedar's object-level decisions. Only IDs cross this read; NICs,
        // addresses, enforcement and identities are loaded for one page.
        let ids = try await query.all(\.$id).compactMap { $0 }
        let readable = try await req.canFilter("vm:read", on: ids.map { IAMNode(type: .virtualMachine, id: $0) })
        let visibleIDs = ids.filter { readable.contains(IAMNode(type: .virtualMachine, id: $0)) }
        let items = try await details(for: paging.slice(visibleIDs), on: req)
        return VMListPage(items: items, total: visibleIDs.count, limit: paging.limit, offset: paging.offset)
    }

    /// Cursor mode: at most `cursorScanBudget` candidates authorized, in
    /// keyset order, and only the returned VMs enriched.
    private static func cursorPage(
        after start: ListCursor?, limit: Int, scope: CandidateScope, matching filters: [MetadataFilter],
        on req: Request
    ) async throws -> VMListPage {
        let projectIDs: [UUID]?
        let vmIDs: [UUID]?
        switch scope {
        case .none:
            return VMListPage(items: [], limit: limit, nextCursor: nil)
        case .unbounded:
            (projectIDs, vmIDs) = (nil, nil)
        case .bounded(let projects, let vms):
            (projectIDs, vmIDs) = (projects, vms)
        }
        let sql = try req.db.requireSQL()

        let budget = ListPaging.cursorScanBudget(limit: limit)
        var cursor = start
        var examined = 0
        var selected: [UUID] = []
        var exhausted = false
        scan: while selected.count < limit && examined < budget {
            let batchSize = min(max(limit, 100), budget - examined)
            let batch = try await candidateBatch(
                after: cursor, projectIDs: projectIDs, vmIDs: vmIDs, matching: filters, size: batchSize, on: sql)
            let readable = try await req.canFilter(
                "vm:read", on: batch.map { IAMNode(type: .virtualMachine, id: $0.id) })
            // A short batch is the end of the candidates. Known before the
            // rows are walked, so a page that fills up on the very last
            // candidate still says the walk is done.
            let lastBatch = batch.count < batchSize
            for (index, row) in batch.enumerated() {
                examined += 1
                cursor = ListCursor(createdMicros: row.created_us, id: row.id)
                if readable.contains(IAMNode(type: .virtualMachine, id: row.id)) {
                    selected.append(row.id)
                    if selected.count == limit {
                        exhausted = lastBatch && index == batch.count - 1
                        break scan
                    }
                }
            }
            if lastBatch {
                exhausted = true
                break
            }
        }

        let items = try await details(for: selected, on: req)
        return VMListPage(items: items, limit: limit, nextCursor: exhausted ? nil : cursor?.encoded)
    }

    private struct CandidateRow: Decodable {
        let id: UUID
        let created_us: Int64
    }

    /// The next `size` candidates after `cursor`, newest first. A VM's
    /// position is its creation time in whole microseconds (exact: PostgreSQL
    /// 14+ `extract` is numeric) and then its id, so the order is total and a
    /// cursor survives the row it names being deleted.
    private static func candidateBatch(
        after cursor: ListCursor?, projectIDs: [UUID]?, vmIDs: [UUID]?, matching filters: [MetadataFilter], size: Int,
        on sql: any SQLDatabase
    ) async throws -> [CandidateRow] {
        let position: SQLQueryString =
            "(extract(epoch from COALESCE(created_at, 'epoch'::timestamptz)) * 1000000)::bigint"
        var query: SQLQueryString = "SELECT id, \(position) AS created_us FROM vms WHERE TRUE"
        if projectIDs != nil || vmIDs != nil {
            let scope: SQLQueryString =
                " AND (project_id = ANY(\(bind: projectIDs ?? [])) OR id = ANY(\(bind: vmIDs ?? [])))"
            query = query + scope
        }
        for filter in filters {
            let condition = try filter.predicate(on: VM.schema)
            query = query + " AND \(condition)"
        }
        if let cursor {
            let after: SQLQueryString =
                " AND (\(position), id) < (\(bind: cursor.createdMicros), \(bind: cursor.id))"
            query = query + after
        }
        let order: SQLQueryString = " ORDER BY \(position) DESC, id DESC LIMIT \(bind: size)"
        return try await sql.raw(query + order).all(decoding: CandidateRow.self)
    }

    /// List responses for `ids`, in the order given, with NICs, addresses,
    /// enforcement and identities loaded for these VMs only.
    private static func details(for ids: [UUID], on req: Request) async throws -> [VMDetailResponse] {
        guard !ids.isEmpty else { return [] }
        let loaded = try await VM.query(on: req.db)
            .filter(\.$id ~~ ids)
            .with(\.$networkInterfaces) {
                $0.with(\.$addresses).with(\.$observedAddresses)
                    .with(\.$logicalNetwork).with(\.$securityGroupMemberships)
            }
            .all()
        let byID = Dictionary(loaded.compactMap { vm in vm.id.map { ($0, vm) } }, uniquingKeysWith: { a, _ in a })
        let visible = ids.compactMap { byID[$0] }

        let enforcement = try await SecurityGroupService.enforcementByVM(
            visible,
            offlineGrace: req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
            on: req.db)

        let identities = try await GuestIdentity.registrations(
            forVMs: visible.compactMap(\.id), on: req.db)

        return visible.compactMap { vm -> VMDetailResponse? in
            guard let id = vm.id else { return nil }
            return VMDetailResponse(
                from: vm,
                securityGroupsEnforced: enforcement[id],
                spiffeId: identities[id]?.spiffeID,
                certificateSpiffeId: identities[id]?.certificateSPIFFEID,
                instanceIdentityPrincipalId: identities[id]?.principalID,
                instanceIdentityStatus: identities[id] == nil ? .revoked : .enabled)
        }
    }

    /// Fetch a VM by its :vmID route parameter and enforce a permission on it.
    ///
    /// Delegates to the shared `Request.authorizedVM(_:action:)` helper so the
    /// per-object authorization logic lives in one place (also used by other VM-scoped
    /// controllers such as `LogsController`).
    private func fetchVMWithAction(req: Request, action: String) async throws -> VM {
        let vmID = try req.requireUUIDParameter("vmID", reason: "Invalid VM ID")

        return try await req.authorizedVM(vmID, action: action)
    }

    func show(req: Request) async throws -> VMDetailResponse {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")
        return try await Self.detail(for: vm, on: req)
    }

    /// The one project role held by this VM's instance identity. This follows
    /// the VM detail authorization boundary instead of requiring visibility
    /// into the project's complete member inventory.
    func projectGrant(req: Request) async throws -> VMProjectGrantResponse {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")
        let vmID = try vm.requireID()
        guard let identity = try await GuestIdentity.registration(forVM: vmID, on: req.db) else {
            return VMProjectGrantResponse(grant: nil)
        }

        let bindings = try await RoleBindingService.activeBindings(
            principalType: .workload,
            principalID: identity.principalID,
            nodeType: .project,
            nodeID: vm.$project.id,
            on: req.db)
        guard let binding = bindings.first else {
            return VMProjectGrantResponse(grant: nil)
        }

        let displayNames = try await RoleDisplayNames.forRoleIDs([binding.roleID], on: req.db)
        return VMProjectGrantResponse(
            grant: ProjectMemberController.ProjectWorkloadGrantResponse(
                registrationId: identity.principalID,
                spiffeId: identity.spiffeID,
                vmId: vmID,
                sandboxId: nil,
                displayName: vm.name,
                role: binding.roleID,
                roleDisplayName: displayNames.displayName(forRoleID: binding.roleID),
                grantedAt: binding.createdAt))
    }

    func create(req: Request) async throws -> Response {
        try await VMCreationWorkflow.create(req: req)
    }
    /// Updates a VM's metadata and, since issue #568, its vCPU/memory sizing.
    ///
    /// Sizing changes take one of two routes:
    ///
    /// * **Resting VM** — the new sizing is simply persisted (raising the
    ///   hot-add ceilings with it, since the next boot spawns a fresh
    ///   hypervisor process). Answers `200` with the updated VM.
    /// * **Running VM** — vCPU growth and memory changes must fit the ceilings
    ///   the running process was spawned with, so they are validated against
    ///   them, reserved against quota, and written as a desired-state change
    ///   with a generation bump. Running vCPU shrink is rejected because the
    ///   backend cannot unplug CPUs reliably. Answers `202` only for a change
    ///   the agent can apply online.
    ///
    /// Metadata-only updates keep their historical `200` + VM body. Changing
    /// labels also takes `IAMRoleRegistry.labelAction` (STR-465).
    func update(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let existingVM = try await fetchVMWithAction(req: req, action: "vm:update")
        let existingVMID = try existingVM.requireID()

        // Decodable rather than Content: `balloonTarget` needs to tell an
        // absent key from an explicit null, which needs a hand-written decode,
        // and Content's Encodable half has nothing to encode here.
        struct UpdateVMRequest: Decodable, ValidatedRequestBody {
            var name: String?
            /// The VM's DNS label (issue #770). Set explicitly: renaming the
            /// VM deliberately does *not* move its records, so this is the
            /// only way its name in DNS changes.
            let hostname: String?
            let description: String?
            /// Target boot vCPU count (issue #568).
            let cpu: Int?
            /// Target memory in bytes (issue #568).
            let memory: Int64?
            /// Operator balloon target in bytes (issue #567 phase 2), doubly
            /// optional so the two ways of "not a number" stay distinct:
            /// `.none` (key absent) leaves the current target alone, while
            /// `.some(nil)` (explicit null) clears it and hands the guest its
            /// whole grant back.
            let balloonTarget: Int64??
            /// The per-instance metadata kill switch (STR-185). Absent leaves
            /// it alone; this is the endpoint an operator hardening a running
            /// workload against SSRF reaches for.
            let metadataEnabled: Bool?
            /// The CPU the guest sees from its next start (STR-413). Stopped VMs only.
            let cpuType: String?
            let labels: [String: String]?
            let annotations: [String: String]?

            enum CodingKeys: String, CodingKey {
                case name, hostname, description, cpu, memory, balloonTarget, metadataEnabled, cpuType
                case labels, annotations
            }

            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decodeIfPresent(String.self, forKey: .name)
                hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
                description = try c.decodeIfPresent(String.self, forKey: .description)
                cpu = try c.decodeIfPresent(Int.self, forKey: .cpu)
                memory = try c.decodeIfPresent(Int64.self, forKey: .memory)
                metadataEnabled = try c.decodeIfPresent(Bool.self, forKey: .metadataEnabled)
                cpuType = try c.decodeIfPresent(String.self, forKey: .cpuType)
                labels = try c.decodeIfPresent([String: String].self, forKey: .labels)
                annotations = try c.decodeIfPresent([String: String].self, forKey: .annotations)
                balloonTarget =
                    c.contains(.balloonTarget)
                    ? .some(try c.decodeIfPresent(Int64.self, forKey: .balloonTarget)) : .none
            }

            mutating func validate() throws {
                name = try Validate.name(name)
                try Validate.text(description)
                try Validate.labels(labels, annotations: annotations)
            }
        }

        let updateRequest = try req.content.decodeValidated(UpdateVMRequest.self)
        let labels = try await req.authorizedLabelChange(
            updateRequest.labels, of: existingVM, at: IAMNode(type: .virtualMachine, id: existingVMID))
        // Unlike labels, annotations are published to the guest, so changing one
        // is a desired-state change like in `patchMetadata`.
        let requestedAnnotations = updateRequest.annotations.flatMap {
            $0 == existingVM.annotations ? nil : $0
        }
        if let requestedAnnotations { existingVM.annotations = requestedAnnotations }

        if let name = updateRequest.name {
            existingVM.name = name
        }

        let originalHostname = existingVM.hostname
        if let hostname = updateRequest.hostname {
            let vmID = try existingVM.requireID()
            let zones = try await DNSZoneService.registrationZones(vmID: vmID, on: req.db)
            existingVM.hostname = try await DNSZoneService.validatedExplicitHostname(
                hostname, forVM: vmID, in: zones, on: req.db)
        }
        // A hostname edit moves this VM's derived records, which are realized
        // by a topology authority that may not be this VM's own agent — and,
        // for a zone attached across sites, not even in its site (STR-39). So
        // it rings the fleet rather than the placement, like a zone edit. The
        // change never bumps the VM's generation: nothing about the VM itself
        // is re-realized, only the network-carried zone it registers into.
        let hostnameChanged = existingVM.hostname != originalHostname

        // None of a hostname edit, the metadata switch or new annotations rides a
        // mutation's own dispatch, so each needs an explicit nudge at whichever
        // of the three exits below it leaves by. A hostname edit is realized by
        // a topology authority that may be neither this VM's agent nor even in
        // its site (STR-39), so it rings the fleet; the other two are served
        // entirely on the VM's own host, so they ring that one. The fleet ring is a superset, which is why this is
        // `else if` rather than two independent sends.
        if let description = updateRequest.description {
            existingVM.description = description
        }

        let newCPU = updateRequest.cpu ?? existingVM.cpu
        let newMemory = updateRequest.memory ?? existingVM.memory
        let newBalloonTarget = updateRequest.balloonTarget ?? existingVM.balloonTarget
        let balloonChanged = newBalloonTarget != existingVM.balloonTarget
        let requestedCPUType = try updateRequest.cpuType.map(Validate.cpuType)
        let cpuTypeChanged = requestedCPUType.map { $0 != existingVM.cpuType } ?? false
        if let requestedCPUType, cpuTypeChanged {
            try await Self.validateCPUTypeChange(of: existingVM, to: requestedCPUType, on: req.db)
        }
        guard newCPU != existingVM.cpu || newMemory != existingVM.memory || balloonChanged || cpuTypeChanged else {
            let guestMetadataChanged = try await req.db.transaction { db in
                try await IdempotencyService.reserve(
                    req.idempotencyContext, actor: actor, on: db)
                guard try await existingVM.lockAndRefresh(on: db) else {
                    throw Abort(.notFound, reason: "VM no longer exists")
                }
                try await Self.requireCommittedCPUType(requestedCPUType, of: existingVMID, on: db)
                let changed = try await Self.applyMetadataUpdate(
                    updateRequest.metadataEnabled, to: existingVM, on: db)
                if requestedAnnotations != nil {
                    try existingVM.requireNotTerminating()
                    try await VMMigrationFreeze.requireSettled(vmID: existingVMID, on: db)
                    guard
                        case .applied = try await existingVM.advanceDesiredStateGeneration(
                            expectedGeneration: existingVM.generation, on: db)
                    else {
                        throw Abort(
                            .internalServerError,
                            reason: "Failed to advance the locked VM generation")
                    }
                }
                try await existingVM.save(labelsBy: actor, authorized: labels, on: db)
                try await IdempotencyService.completeSynchronousResponse(
                    req.idempotencyContext,
                    actor: actor,
                    resourceKind: .virtualMachine,
                    resourceID: existingVMID,
                    responseStatus: .ok,
                    on: db)
                return changed || requestedAnnotations != nil
            }
            await Self.nudgeAfterMetadataOrHostnameUpdate(
                hostnameChanged: hostnameChanged,
                guestMetadataChanged: guestMetadataChanged,
                placedAgentId: existingVM.hypervisorId,
                app: req.application)
            return try await Self.detailResponse(for: existingVM, on: req)
        }

        try Self.validateSizing(cpu: newCPU, memory: newMemory, balloonTarget: newBalloonTarget)

        try Self.validateAppleResize(vm: existingVM, balloonTarget: newBalloonTarget)
        if existingVM.hypervisorType == .appleVirtualization {
            try await AppleVirtualizationValidation.requireMemory(
                newMemory, agentID: existingVM.hypervisorId, on: req.db)
        }

        let growthMutationID = UUID()
        let growthClaim = NIOLockedValueBox<WorkloadResourceClassService.GrowthClaim?>(nil)
        do {
            let project = try await existingVM.project(on: req.db)
            // A resting VM can apply the new sizing without live-unplug support.
            // QEMU/libvirt still has a persistent definition to update, so this
            // generation must reach the placed agent before it is converged.
            guard existingVM.status == .running else {
                guard existingVM.status == .created || existingVM.status == .shutdown || existingVM.status == .error
                else {
                    throw Abort(
                        .conflict,
                        reason: "A VM can only be resized while it is running or stopped (this one is "
                            + "\(existingVM.status.protocolValue))")
                }
                try await Self.requirePlacedResizeCapacity(
                    vm: existingVM, newCPU: newCPU, newMemory: newMemory, on: req)
                try await req.db.transaction { db in
                    try await IdempotencyService.reserve(
                        req.idempotencyContext, actor: actor, on: db)
                    guard try await existingVM.lockAndRefresh(on: db) else {
                        throw Abort(.notFound, reason: "VM no longer exists")
                    }
                    try await labels?.apply(to: existingVM, on: db)
                    // A start can commit before its first running observation.
                    // Never widen the spawn ceilings after that point.
                    guard existingVM.desiredStatus == .shutdown,
                        existingVM.status == .created || existingVM.status == .shutdown || existingVM.status == .error
                    else {
                        throw Abort(.conflict, reason: "VM is no longer stopped. Retry the resize.")
                    }
                    let committed = try await Self.committedVMSizing(existingVMID, on: db)
                    let lockedCPU = updateRequest.cpu ?? committed.cpu
                    let lockedMemory = updateRequest.memory ?? committed.memory
                    let lockedBalloonTarget = updateRequest.balloonTarget ?? committed.balloonTarget
                    try Self.validateSizing(
                        cpu: lockedCPU, memory: lockedMemory, balloonTarget: lockedBalloonTarget)
                    // Reconciliation may have changed the observed state while we waited for the row lock.
                    try Self.validateAppleResize(vm: existingVM, balloonTarget: lockedBalloonTarget)
                    if existingVM.hypervisorType == .appleVirtualization {
                        try await AppleVirtualizationValidation.requireMemory(
                            lockedMemory, agentID: existingVM.hypervisorId, on: db)
                    }
                    _ = try await Self.applyMetadataUpdate(
                        updateRequest.metadataEnabled, to: existingVM, on: db)
                    try await QuotaEnforcementService.reserveVMResize(
                        for: project, environment: existingVM.environment,
                        vcpuDelta: lockedCPU - committed.cpu,
                        memoryDelta: lockedMemory - committed.memory, on: db)
                    let claim = try await WorkloadResourceClassService.prepareVMResize(
                        existingVM, cpu: lockedCPU, memory: lockedMemory, mutationID: growthMutationID,
                        coordination: req.application.coordination, on: db)
                    growthClaim.withLockedValue { $0 = claim }
                    existingVM.cpu = lockedCPU
                    existingVM.memory = lockedMemory
                    existingVM.balloonTarget = lockedBalloonTarget
                    existingVM.maxCpu = max(committed.maxCPU, lockedCPU)
                    existingVM.maxMemory = max(committed.maxMemory, lockedMemory)
                    let lockedCPUType = requestedCPUType ?? committed.cpuType
                    if lockedCPUType != committed.cpuType {
                        // Asked again under the lock, in case the VM was started in the meantime.
                        try await Self.validateCPUTypeChange(of: existingVM, to: lockedCPUType, on: db)
                    }
                    existingVM.cpuType = lockedCPUType
                    try VMCPUTypePolicy.validate(
                        lockedCPUType,
                        hypervisor: existingVM.hypervisorType,
                        architecture: try await existingVM.$sourceImage.get(on: db)?.architecture,
                        maxMemory: existingVM.maxMemory)
                    // The stopped VM still has a desired-state entry the agent
                    // syncs on; bump so the new spec isn't dropped as stale.
                    let expectedGeneration = existingVM.generation
                    guard
                        case .applied = try await existingVM.advanceDesiredStateGeneration(
                            expectedGeneration: expectedGeneration, on: db)
                    else {
                        throw Abort(
                            .internalServerError,
                            reason: "Failed to advance the locked VM generation")
                    }
                    try await existingVM.save(labelsBy: actor, on: db)
                    try await IdempotencyService.completeSynchronousResponse(
                        req.idempotencyContext,
                        actor: actor,
                        resourceKind: .virtualMachine,
                        resourceID: existingVMID,
                        responseStatus: .ok,
                        on: db)
                }
                if let placedAgentId = existingVM.hypervisorId {
                    await req.application.agentService.syncDesiredState(agentId: placedAgentId)
                }
                await Self.nudgeAfterMetadataOrHostnameUpdate(
                    hostnameChanged: hostnameChanged,
                    // The generation sync above already carries this switch to the
                    // placed agent. Only the fleet-scoped hostname nudge remains.
                    guestMetadataChanged: false,
                    placedAgentId: existingVM.hypervisorId,
                    app: req.application)
                return try await Self.detailResponse(for: existingVM, on: req)
            }

            try Self.validateRunningResize(
                vm: existingVM, requestedCPU: updateRequest.cpu, newCPU: newCPU, newMemory: newMemory)
            try await Self.requirePlacedResizeCapacity(
                vm: existingVM, newCPU: newCPU, newMemory: newMemory, on: req)
            let accepted = try await req.resourceMutation.accept(
                .resize, on: existingVM, actor: actor, dispatch: .stateSync,
                on: req.db, app: req.application
            ) { @Sendable db in
                guard existingVM.status == .running, existingVM.desiredStatus != .absent else {
                    throw Abort(.conflict, reason: "VM is no longer running. Retry the resize.")
                }
                // `accept` saves the VM, with the labels this request changes.
                try await LabelChange.attribute(to: actor, on: db)
                try await labels?.apply(to: existingVM, on: db)
                // `accept` took and refreshed the row lock before entering this
                // closure, so a placement that won the race is visible to the
                // capability gate and a placement still waiting must schedule
                // from the value persisted here.
                _ = try await Self.applyMetadataUpdate(
                    updateRequest.metadataEnabled, to: existingVM, on: db)
                try await Self.requireCommittedCPUType(requestedCPUType, of: existingVMID, on: db)
                // Lock the row and recompute the deltas against what it says right
                // now. This is the one guard the dropped "operation already
                // pending" mutex was actually load-bearing for (STR-147): the
                // sizing above was read before the transaction, so two concurrent
                // resizes would each charge quota for the same delta and the
                // project would be under-counted by one of them. `accept` already
                // holds this row's lock, so the read below sees the winner's
                // committed sizing — which is what makes the delta right rather
                // than merely refused.
                let committed = try await Self.committedVMSizing(existingVMID, on: db)
                let lockedCPU = updateRequest.cpu ?? committed.cpu
                let lockedMemory = updateRequest.memory ?? committed.memory
                let lockedBalloonTarget = updateRequest.balloonTarget ?? committed.balloonTarget
                try Self.validateSizing(
                    cpu: lockedCPU, memory: lockedMemory, balloonTarget: lockedBalloonTarget)
                try Self.validateRunningResize(
                    vm: existingVM, requestedCPU: updateRequest.cpu, newCPU: lockedCPU, newMemory: lockedMemory)
                try Self.validateAppleResize(vm: existingVM, balloonTarget: lockedBalloonTarget)
                try await QuotaEnforcementService.reserveVMResize(
                    for: project, environment: existingVM.environment,
                    vcpuDelta: lockedCPU - committed.cpu,
                    memoryDelta: lockedMemory - committed.memory, on: db)
                let claim = try await WorkloadResourceClassService.prepareVMResize(
                    existingVM, cpu: lockedCPU, memory: lockedMemory, mutationID: growthMutationID,
                    coordination: req.application.coordination, on: db)
                growthClaim.withLockedValue { $0 = claim }
                existingVM.cpu = lockedCPU
                existingVM.memory = lockedMemory
                // Deliberately not a quota movement: ballooning reclaims memory
                // opportunistically, the grant the project is charged for is
                // still committed, and the guest takes it all back the moment the
                // target is cleared.
                existingVM.balloonTarget = lockedBalloonTarget
                // Desired status is unchanged — this is a spec change — but the
                // generation must still advance for the agent to apply it. The
                // generation it builds on came from `accept`'s refresh, so the
                // loser of a race lands strictly above the winner rather than
                // reusing its number.
            }
            // The resize's own dispatch reaches this VM's agent and its site
            // controller — which already covers a kill-switch edge riding along,
            // since the sync it triggers is the whole desired entry. A hostname
            // edge needs the wider ring, and that is what this call is for; the
            // redundant placement ring in the other branch is harmless (identical
            // syncs diff to nothing on the agent) and keeps one exit rule.
            await Self.nudgeAfterMetadataOrHostnameUpdate(
                hostnameChanged: hostnameChanged,
                guestMetadataChanged: false,
                placedAgentId: existingVM.hypervisorId,
                app: req.application)
            return try await Self.acceptedResponse(for: existingVM, accepted, on: req)
        } catch {
            await WorkloadResourceClassService.releaseRolledBackGrowth(
                growthClaim.withLockedValue { $0 },
                vmID: existingVMID, coordination: req.application.coordination, on: req.db)
            throw error
        }
    }

    /// Replaces the guest-visible annotations and authorized-key list without
    /// recreating or rebooting the VM (STR-66).
    ///
    /// The payload and generation advance in one row-locking transaction. A
    /// newer generation is what prevents a delayed sync from putting an older
    /// metadata document back after a rotation; the placed agent is then rung
    /// through the replica-aware desired-state doorbell so the new document
    /// lands promptly rather than waiting for its periodic fetch.
    func patchMetadata(req: Request) async throws -> Response {
        let existingVM = try await fetchVMWithAction(req: req, action: "vm:update")
        let patch = try req.content.decodeValidated(PatchVMMetadataRequest.self)
        let vmID = try existingVM.requireID()

        let (updatedVM, changed) = try await req.db.transaction { db -> (VM, Bool) in
            guard try await existingVM.lockAndRefresh(on: db),
                let committed = try await VM.find(vmID, on: db)
            else {
                throw Abort(.notFound, reason: "VM no longer exists")
            }

            let nextAnnotations = patch.annotations ?? committed.annotations
            let nextAuthorizedKeys = patch.sshAuthorizedKeys ?? committed.sshAuthorizedKeys
            let changed =
                nextAnnotations != committed.annotations
                || nextAuthorizedKeys != committed.sshAuthorizedKeys
            guard changed else { return (committed, false) }
            try await VMMigrationFreeze.requireSettled(vmID: vmID, on: db)

            committed.annotations = nextAnnotations
            committed.setSSHAuthorizedKeys(nextAuthorizedKeys)
            let expectedGeneration = committed.generation
            guard
                case .applied = try await committed.advanceDesiredStateGeneration(
                    expectedGeneration: expectedGeneration, on: db)
            else {
                throw Abort(
                    .internalServerError,
                    reason: "Failed to advance the locked VM generation")
            }
            try await committed.save(on: db)
            return (committed, true)
        }

        if changed, let placedAgentId = updatedVM.hypervisorId {
            await req.application.agentService.syncDesiredState(agentId: placedAgentId)
        }
        return try await Self.detailResponse(for: updatedVM, on: req)
    }

    /// Turn the VM's X.509 certificates on or off (STR-167).
    ///
    /// No generation moves: this changes nothing about the VM that its agent
    /// has to converge. The agent hears of it in the next desired state.
    func setCertificateIssuance(req: Request) async throws -> VMDetailResponse {
        _ = try req.requireActingPrincipal()
        let vm = try await fetchVMWithAction(req: req, action: "vm:update")
        let vmID = try vm.requireID()
        let enabled = try req.content.decode(GuestCertificateIssuanceRequest.self).enabled
        let trustDomain =
            enabled
            ? try await GuestCertificatePolicy.trustDomain(forProject: vm.$project.id, req: req)
            : nil

        let changed = try await req.db.transaction { db -> GuestIdentityAudit.Subject? in
            guard try await vm.lockAndRefresh(on: db), vm.desiredStatus != .absent else {
                throw Abort(.conflict, reason: "VM is being deleted")
            }
            guard
                let registration = try await WorkloadRegistration.query(on: db)
                    .filter(\.$vm.$id == vmID).first()
            else { throw Abort(.conflict, reason: "This VM's identity has been revoked") }
            guard try await registration.setCertificateIssuance(inTrustDomain: trustDomain, on: db) else {
                return nil
            }
            return try await GuestIdentityAudit.Subject(
                .init(vm), spiffeID: registration.certificateSPIFFEID, on: db)
        }
        if let changed {
            await GuestIdentityAudit.issuanceChanged(to: enabled, for: changed, req: req)
        }
        if let agentID = vm.hypervisorId {
            await req.application.agentService.syncDesiredState(agentId: agentID)
        }
        return try await Self.detail(for: vm, on: req)
    }

    private static func validateAppleResize(vm: VM, balloonTarget: Int64?) throws {
        guard vm.hypervisorType == .appleVirtualization else { return }
        guard balloonTarget == nil else {
            throw Abort(.badRequest, reason: "Apple Virtualization does not support balloon targets")
        }
        guard vm.status == .created || vm.status == .shutdown else {
            throw Abort(.unprocessableEntity, reason: "Shut down this Apple Virtualization VM before resizing it")
        }
    }

    private static func validateRunningResize(
        vm: VM, requestedCPU: Int?, newCPU: Int, newMemory: Int64
    ) throws {
        // The running-resize contract is online. libvirt deliberately does
        // not attempt vCPU unplug because guest support is unreliable; writing
        // only the persistent definition would make this request look
        // converged while `virsh vcpucount --live` still showed the old count.
        // Refuse before quota or generation moves when the current desired
        // count is also known to be the live count. While another resize is
        // pending, `cpu` is only its desired value: a 2 -> 6 request followed
        // by 2 -> 4 is still growth from the last observed runtime and retains
        // ResourceMutation's last-writer-wins contract. The libvirt guard is
        // authoritative if the runtime races ahead of the control-plane report.
        if let requestedCPU,
            requestedCPU < vm.cpu,
            vm.conditions.converged
        {
            throw Self.runningVCPUShrinkAbort(from: vm.cpu, to: requestedCPU)
        }

        // Online resize: the ceilings were fixed when the process spawned, so
        // exceeding them is a `422` naming the restart as the remedy rather
        // than an operation that could never converge.
        guard newCPU <= vm.maxCpu else {
            throw Abort(
                .unprocessableEntity,
                reason: "This VM was started with a maximum of \(vm.maxCpu) vCPUs; "
                    + "restart it to grow beyond that")
        }
        guard newMemory <= vm.maxMemory else {
            throw Abort(
                .unprocessableEntity,
                reason: "This VM was started with a maximum of \(vm.maxMemory) bytes of memory; "
                    + "restart it to grow beyond that")
        }
    }

    private static func runningVCPUShrinkAbort(from current: Int, to requested: Int) -> Abort {
        Abort(
            .unprocessableEntity,
            reason: "Cannot reduce a running VM from \(current) to \(requested) vCPUs: "
                + "live vCPU unplug is not supported. Stop the VM, resize it, then start it again; "
                + "no resize was recorded.")
    }

    private static func validateSizing(cpu: Int, memory: Int64, balloonTarget: Int64?) throws {
        guard cpu > 0 else { throw Abort(.badRequest, reason: "'cpu' must be positive") }
        guard memory > 0 else { throw Abort(.badRequest, reason: "'memory' must be positive") }
        guard cpu <= Self.maxHotpluggableCPUs else {
            throw Abort(.badRequest, reason: "'cpu' must not exceed \(Self.maxHotpluggableCPUs)")
        }
        // A stopped VM raises its own `maxMemory` to the new sizing, so this
        // one bound covers the ceiling too.
        guard memory <= WorkloadSizeLimits.maxMemoryBytes else {
            throw Abort(
                .badRequest,
                reason: "'memory' must not exceed \(WorkloadSizeLimits.maxMemoryBytes) bytes")
        }
        if let balloonTarget {
            // A target is a reclaim floor within the grant. Re-checking this
            // relation under the row lock matters when memory and balloon
            // updates race and each began from the other's old value.
            guard balloonTarget <= memory else {
                throw Abort(
                    .badRequest,
                    reason: "'balloonTarget' must not exceed the VM's memory (\(memory) bytes); "
                        + "raise 'memory' to give the guest more")
            }
            guard balloonTarget >= Self.minimumBalloonTargetBytes else {
                throw Abort(
                    .badRequest,
                    reason: "'balloonTarget' must be at least \(Self.minimumBalloonTargetBytes) bytes; "
                        + "a smaller target would leave the guest too little memory to stay alive")
            }
        }
    }

    /// Rejects a placed resize before quota, sizing, or generation mutate.
    /// The node repeats this decision authoritatively; this last-reported check
    /// keeps requests that are already impossible out of reconciliation.
    private static func requirePlacedResizeCapacity(
        vm: VM, newCPU: Int, newMemory: Int64, on req: Request
    ) async throws {
        guard let agentIDString = vm.hypervisorId else {
            // A stopped, unplaced VM is sized before placement and relies on
            // the scheduler. A running VM without a placement is inconsistent
            // and cannot safely accept host-bound growth.
            guard vm.status != .running else {
                throw Abort(.conflict, reason: "This running VM has no placed agent to validate resize capacity")
            }
            return
        }
        guard let agentID = UUID(uuidString: agentIDString),
            let agent = try await Agent.find(agentID, on: req.db)
        else {
            throw Abort(.conflict, reason: "The VM's placed agent is no longer available")
        }
        // Burstable growth is priced by its class. `prepareVMResize` checks that
        // price against the host inside the transaction that commits it.
        guard vm.resourceClass?.policy.kind != .burstable else { return }

        let cpuGrowth = max(0, newCPU - vm.cpu)
        let memoryGrowth: Int64
        if vm.hypervisorType == .qemu, newMemory > vm.memory {
            guard let architecture = agent.cpuArchitecture else {
                throw Abort(
                    .conflict,
                    reason: "Agent `\(agent.name)` has not reported its CPU architecture; "
                        + "QEMU resize capacity cannot be validated")
            }
            // QEMU reserves only the block-aligned hot-add region the agent can
            // realize, not the raw maxMemory request. Recompute both sides with
            // the placed host's architecture so sub-block headroom is charged
            // when a stopped resize turns it into guest memory.
            let currentReservation = WorkloadMemoryReservation.vm(
                memoryBytes: vm.memory,
                maxMemoryBytes: vm.maxMemory, hypervisorType: .qemu,
                architecture: architecture,
                qemuOverheadBytes: agent.memoryAccounting?.qemuOverheadBytes
                    ?? WorkloadMemoryReservation.defaultQEMUOverheadBytes
            ).effectiveBytes
            let requestedReservation = WorkloadMemoryReservation.vm(
                memoryBytes: newMemory,
                maxMemoryBytes: max(vm.maxMemory, newMemory), hypervisorType: .qemu,
                architecture: architecture,
                qemuOverheadBytes: agent.memoryAccounting?.qemuOverheadBytes
                    ?? WorkloadMemoryReservation.defaultQEMUOverheadBytes
            ).effectiveBytes
            memoryGrowth = max(0, requestedReservation - currentReservation)
        } else if vm.hypervisorType == .qemu {
            // Alignment can make the recomputed reservation move upward while
            // the guest grant moves downward. A true shrink never needs new
            // capacity, regardless of that representational artifact.
            memoryGrowth = 0
        } else {
            memoryGrowth = max(0, newMemory - vm.memory)
        }
        guard cpuGrowth > 0 || memoryGrowth > 0 else { return }

        let active =
            await req.application.coordination.activeReservations(agentIds: [agentIDString])[
                agentIDString] ?? .zero
        let reservedCPU = active.cpuMicroUnits
        let reservedMemory = max(Int64(0), active.memory)
        let availableCPU =
            agent.availableCPUMicroUnits
            ?? WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: agent.availableCPU)
        let effectiveCPUMicroUnits = reservedCPU >= availableCPU ? 0 : availableCPU - reservedCPU
        let effectiveCPU = Int(effectiveCPUMicroUnits / 1_000_000)
        let effectiveMemory = reservedMemory >= agent.availableMemory ? 0 : agent.availableMemory - reservedMemory
        guard WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: cpuGrowth) <= effectiveCPUMicroUnits,
            memoryGrowth <= effectiveMemory
        else {
            throw Abort(
                .conflict,
                reason: "Agent `\(agent.name)` has \(effectiveCPU) vCPUs and "
                    + "\(effectiveMemory.formattedByteSize) effectively available after active placements; "
                    + "this resize requests \(cpuGrowth) additional vCPUs and "
                    + "\(memoryGrowth.formattedByteSize) additional memory")
        }
    }

    /// Applies the metadata switch from a row-locking transaction so a racing
    /// placement or update cannot make this request save stale VM state.
    ///
    /// When the request omits the field, adopt the committed value before the
    /// whole-model save. Otherwise a request loaded before a competing switch
    /// update could silently write that update back even though it said
    /// nothing about metadata.
    private static func applyMetadataUpdate(
        _ requested: Bool?, to vm: VM, on db: any Database
    ) async throws -> Bool {
        let vmID = try vm.requireID()
        guard let committed = try await VM.find(vmID, on: db) else {
            throw Abort(.notFound, reason: "VM no longer exists")
        }
        if committed.hypervisorType == .appleVirtualization {
            guard requested != true else {
                throw Abort(.badRequest, reason: "Apple Virtualization NAT has no instance metadata service")
            }
            vm.metadataEnabled = false
            return committed.metadataEnabled
        }
        guard let requested else {
            vm.metadataEnabled = committed.metadataEnabled
            return false
        }

        vm.metadataEnabled = requested
        return requested != committed.metadataEnabled
    }

    private static func nudgeAfterMetadataOrHostnameUpdate(
        hostnameChanged: Bool,
        guestMetadataChanged: Bool,
        placedAgentId: String?,
        app: Application
    ) async {
        if hostnameChanged {
            await app.agentService.syncDesiredStateToFleet()
        } else if guestMetadataChanged, let placedAgentId {
            await app.agentService.syncDesiredState(agentId: placedAgentId)
        }
    }

    /// Refuses an update that had no CPU type to change when it was read, but
    /// has one now, because another update was first.
    private static func requireCommittedCPUType(
        _ requested: VMCPUType?, of id: UUID, on db: any Database
    ) async throws {
        guard let requested else { return }
        guard try await committedVMSizing(id, on: db).cpuType == requested else {
            throw Abort(.conflict, reason: "The VM's CPU type was just changed by another request. Try again")
        }
    }

    /// The VM's committed sizing, read inside the mutation transaction — where
    /// `ResourceMutation.accept` already holds the row lock, so this sees what
    /// a racing resize committed rather than the request's own stale snapshot.
    ///
    /// Read here rather than adopted by `accept`'s refresh because sizing is
    /// mutation-owned state: the refresh deliberately leaves it alone so this
    /// request's explicit fields are not overwritten before they are merged.
    private static func committedVMSizing(_ id: UUID, on db: any Database) async throws -> CommittedVMSizing {
        let sql = try db.requireSQL()
        guard
            let row = try await sql.raw(
                "SELECT cpu, max_cpu, memory, max_memory, balloon_target, cpu_type FROM vms WHERE id = \(bind: id)"
            ).first(decoding: CommittedVMSizing.self)
        else {
            throw Abort(.notFound, reason: "VM no longer exists")
        }
        return row
    }

    private struct CommittedVMSizing: Decodable {
        let cpu: Int
        let maxCPU: Int
        let memory: Int64
        let maxMemory: Int64
        let balloonTarget: Int64?
        let cpuType: VMCPUType

        enum CodingKeys: String, CodingKey {
            case cpu, memory
            case maxCPU = "max_cpu"
            case maxMemory = "max_memory"
            case balloonTarget = "balloon_target"
            case cpuType = "cpu_type"
        }
    }

    /// Upper bound on a VM's vCPU count, and so on the hotplug slots QEMU is
    /// spawned with. Well above any host Strato schedules onto, low enough
    /// that a mistyped ceiling can't produce an unbootable machine. Shared
    /// with the sandbox path, which bounds its `cpus` against the same figure.
    static let maxHotpluggableCPUs = WorkloadSizeLimits.maxVCPUs

    /// Floor on an operator's balloon target (issue #567 phase 2). A guest
    /// squeezed below this has no realistic chance of staying up — the point
    /// where a mis-sized target stops being aggressive and starts being an
    /// OOM — so the API refuses it rather than reclaiming a guest to death.
    static let minimumBalloonTargetBytes: Int64 = 128 * 1024 * 1024

    /// The VM detail DTO with its NIC children loaded. The DTO, not the model:
    /// the raw `VM` encoding would expose fields that must stay server-side
    /// (cloud-init user_data can carry secrets).
    static func detailResponse(for vm: VM, on req: Request) async throws -> Response {
        try await detail(for: vm, on: req).encodeResponse(for: req)
    }

    /// - Parameter resolvingEnforcement: whether to ask whether the VM's
    ///   security groups are actually enforced. That answer costs its own
    ///   queries and means nothing for a VM being torn down, so the delete path
    ///   skips it and reports `nil` — "unknown", which is the truth there.
    static func detail(
        for vm: VM,
        on req: Request,
        resolvingEnforcement: Bool = true,
        database: (any Database)? = nil
    ) async throws -> VMDetailResponse {
        let database = database ?? req.db
        try await loadInterfaces(for: vm, on: database)
        let identity = try await GuestIdentity.registration(forVM: vm.requireID(), on: database)
        let enforcement =
            resolvingEnforcement
            ? try await SecurityGroupService.enforcement(
                for: vm,
                offlineGrace: req.controlPlaneConfiguration.double(
                    .siteControllerOfflineGraceSeconds),
                on: database) : nil
        return VMDetailResponse(
            from: vm,
            securityGroupsEnforced: enforcement,
            // Deliberately not behind `resolvingEnforcement`: that flag exists
            // because the enforcement walk costs its own queries and answers
            // nothing for a VM being torn down. This is one indexed point
            // lookup, and a client polling a delete still wants to know which
            // identity is going away.
            spiffeId: identity?.spiffeID,
            certificateSpiffeId: identity?.certificateSPIFFEID,
            instanceIdentityPrincipalId: identity?.principalID,
            instanceIdentityStatus: identity == nil ? .revoked : .enabled)
    }

    /// The `202` body every accepted VM lifecycle mutation answers with
    /// (STR-147): the VM as the mutation left it, plus the generation its
    /// `conditions.observedGeneration` has to reach.
    ///
    /// The full detail DTO rather than a bare id — a client that just resized
    /// or started a VM re-renders from this and only then starts polling, which
    /// is one fewer round trip than the operation object ever gave it.
    /// Internal, not private: the checkpoint handlers in
    /// `VMSnapshotController.swift` extend this same type from another file and
    /// answer a restore with the VM's own accepted-mutation shape (STR-151).
    static func acceptedResponse(
        for vm: VM, _ accepted: ResourceMutation.Accepted, on req: Request,
        resolvingEnforcement: Bool = true
    ) async throws -> Response {
        try await AcceptedMutation(
            detail(for: vm, on: req, resolvingEnforcement: resolvingEnforcement), accepted
        ).acceptedResponse()
    }

    // MARK: - Exec (STR-81)

    /// `POST /api/vms/:id/actions/run`: accept a durable captured command and
    /// queue its exec stream on the replica that owns the VM's agent socket.
    func runCommand(req: Request) async throws -> Response {
        let vm = try await fetchVMWithAction(req: req, action: "vm:runCommand")
        let vmID = try vm.requireID()
        let run = try req.content.decodeValidated(VMRunCommandRequest.self)
        let executionID = UUID()
        let execution = try await acceptRunCommand(
            req: req, vm: vm, run: run, executionID: executionID, idempotency: req.idempotencyContext, on: req.db)
        do {
            try await req.application.replicaBridge.deliver(
                GuestExecStartMessage(
                    resourceKind: .virtualMachine,
                    resourceId: vmID.uuidString,
                    sessionKind: .recorded,
                    sessionId: executionID.uuidString,
                    command: run.command,
                    env: run.env,
                    workingDir: run.workingDir,
                    tty: false),
                agentKey: execution.agentKey)
        } catch let error as ReplicaMessageBridge.DeliveryError where !error.isDefinitive {
            req.logger.warning(
                "VM command delivery outcome is unknown; leaving operation pending",
                metadata: [
                    "executionId": .string(executionID.uuidString),
                    "strato.agent.identity": .string(execution.agentKey),
                    "error": .string(error.localizedDescription),
                ])
        } catch {
            await req.vmCommandExecutionService.markDispatchFailed(
                id: executionID, reason: "Could not dispatch command: \(error.localizedDescription)")
        }

        guard let stored = try await VMCommandExecution.find(executionID, on: req.db) else {
            throw Abort(.internalServerError, reason: "Command execution disappeared after acceptance")
        }
        let response = Response(status: .accepted)
        try response.content.encode(try await stored.operationResponse(on: req.db))
        return response
    }

    /// Shared acceptance path: the fleet owns queueing, but every child uses
    /// the same eligibility, attribution and durable command contract. The caller
    /// has checked `vm:runCommand` on `vm`.
    func acceptRunCommand(
        req: Request, vm: VM, run: VMRunCommandRequest, executionID: UUID = UUID(),
        idempotency: IdempotencyRequestContext? = nil, on db: any Database, recordAudit: Bool = true
    ) async throws -> VMCommandExecution {
        let actor = try req.requireActingPrincipal()
        let vmID = try vm.requireID()

        guard vm.isRunning else {
            throw Abort(
                .badRequest,
                reason: "VM must be running to run a command. Current state: \(vm.status.protocolValue)")
        }
        guard vm.guestAgentEnabled else {
            throw Abort(
                .badRequest,
                reason: "Running a command requires a VM created with the Strato guest agent enabled")
        }
        guard let agentIDString = vm.hypervisorId,
            let agentID = UUID(uuidString: agentIDString),
            let agent = try await Agent.find(agentID, on: db)
        else {
            throw Abort(.conflict, reason: "VM is not placed on an available agent")
        }
        guard agent.supportsGuestExec(for: vm.hypervisorType) else {
            throw Abort(
                .serviceUnavailable,
                reason: "Agent '\(agent.name)' does not support VM guest exec for \(vm.hypervisorType.protocolValue)")
        }

        let auditContext = await GuestExecutionAudit.makeContext(
            resourceID: vmID,
            projectID: vm.$project.id,
            correlationID: executionID.uuidString,
            argv: run.command,
            on: req)
        let execution = try await db.transaction { db in
            // First, so that a repeat uses up no slot of the limits.
            try await IdempotencyService.reserve(idempotency, actor: MutationActor(principal: actor), on: db)
            try await VMExecSessionLimits.admitRun(projectID: vm.$project.id, vmID: vmID, on: db)
            let acceptedAt = try await ClusterClock.read(on: db)
            let execution = VMCommandExecution(
                id: executionID,
                vmID: vmID,
                actor: actor,
                agentKey: agent.identity.key,
                deadline: acceptedAt.date.addingTimeInterval(
                    VMCommandExecutionService.completionBudget),
                actorUsername: auditContext.username,
                apiKeyID: auditContext.apiKeyID,
                organizationID: auditContext.organizationID,
                projectID: vm.$project.id,
                sourceIP: auditContext.sourceIP,
                adminBypass: auditContext.adminBypass)
            try await execution.create(command: run.command, on: db)
            if let idempotency {
                // Kept from the start, because a later answer can hold output,
                // which may not outlive the command's own record.
                let body = Response(status: .accepted)
                try body.content.encode(try execution.operationResponse(payload: nil), as: .json)
                try await IdempotencyService.completeSynchronousResponse(
                    idempotency, actor: MutationActor(principal: actor), resourceKind: .vmCommand,
                    resourceID: executionID, responseStatus: .accepted, responseBody: body.body.data, on: db)
            }
            return execution
        }
        if recordAudit {
            let requestedAuditRecord = GuestExecutionAudit.makeCommandRequestedRecord(auditContext)
            await req.audit.recordFailOpen(requestedAuditRecord)
        }

        return execution
    }

    /// `POST /api/vms/:id/exec`: mint an exec session inside a running VM.
    /// The process starts only when the caller attaches to the returned
    /// WebSocket path.
    func exec(req: Request) async throws -> Response {
        let caller = try req.requireActingPrincipal()
        let vm = try await fetchVMWithAction(req: req, action: "vm:exec")
        let vmID = try vm.requireID()

        let execRequest = try req.content.decode(GuestExecRequest.self)
        try execRequest.validate()

        guard vm.isRunning else {
            throw Abort(
                .badRequest,
                reason: "VM must be running to exec. Current state: \(vm.status.protocolValue)")
        }

        guard vm.guestAgentEnabled else {
            throw Abort(
                .badRequest,
                reason: "VM exec requires a VM created with the Strato guest agent enabled")
        }

        guard let agentIdString = vm.hypervisorId,
            let agentId = UUID(uuidString: agentIdString)
        else {
            throw Abort(.conflict, reason: "VM is not placed on any agent")
        }

        guard let agent = try await Agent.find(agentId, on: req.db) else {
            throw Abort(.internalServerError, reason: "Agent not found for VM")
        }

        // A virtio-vsock device does not prove that this agent build has the
        // node-agent bridge that speaks the guest exec protocol. Fail closed
        // until the assigned backend explicitly advertises STR-82 support;
        // otherwise every successfully minted session would be rejected by
        // the production agent after attach.
        guard agent.supportsGuestExec(for: vm.hypervisorType) else {
            throw Abort(
                .serviceUnavailable,
                reason:
                    "Agent '\(agent.name)' does not support VM guest exec for \(vm.hypervisorType.protocolValue)"
            )
        }

        // Any replica can serve this: `AgentSessionRelay` reaches the agent
        // through whichever one holds its socket.
        guard await req.application.agentSessionRelay.canReach(agentKey: agent.identity.key) else {
            throw Abort(
                .serviceUnavailable, reason: "Agent '\(agent.name)' is not connected to the control plane")
        }

        let sessionUUID = UUID()
        let sessionId = sessionUUID.uuidString
        let auditContext = await GuestExecutionAudit.makeContext(
            resourceID: vmID,
            projectID: vm.$project.id,
            correlationID: sessionId,
            argv: execRequest.command,
            on: req)
        try await VMExecSessionLimits.reserve(
            id: sessionUUID, vmID: vmID, caller: caller, username: req.auditUsername, on: req.db)
        let session = req.guestExecSessionManager.createPendingSession(
            sessionId: sessionId,
            resourceKind: .virtualMachine,
            resourceId: vmID.uuidString,
            agentKey: agent.identity.key,
            ownerID: caller.id,
            command: execRequest.command,
            env: execRequest.env,
            workingDir: execRequest.workingDir,
            tty: execRequest.tty ?? false,
            rows: execRequest.rows,
            cols: execRequest.cols,
            outputMode: execRequest.outputMode ?? .raw,
            auditContext: auditContext
        )
        await req.guestExecSessionManager.sharePendingSession(session)
        let requestedAuditRecord = GuestExecutionAudit.makeExecRequestedRecord(auditContext)
        await req.audit.recordFailOpen(requestedAuditRecord)

        let response = Response(status: .created)
        try response.content.encode(
            GuestExecSessionResponse(
                sessionId: session.sessionId,
                websocketPath: "/api/vms/\(vmID.uuidString)/exec/\(session.sessionId)/attach",
                expiresAt: session.expiresAt,
                outputMode: session.outputMode
            ))
        return response
    }

    func liveExecSessions(req: Request) async throws -> [LiveVMExecSession] {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")
        return try await VMExecSessionLimits.list(vmID: vm.requireID(), on: req.db)
    }

    func terminateExecSession(req: Request) async throws -> HTTPStatus {
        let vm = try await fetchVMWithAction(req: req, action: "vm:exec")
        guard let id = req.parameters.get("sessionID", as: UUID.self) else { throw Abort(.badRequest) }
        try await VMExecSessionLimits.requestTermination(id: id, vmID: vm.requireID(), on: req.db)
        return .accepted
    }

    func delete(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:delete")

        // Deletion via state sync: desired becomes `.absent`, the VM is
        // stamped with the finalizers its teardown owes, the agent tears the
        // VM down on its next sync, and the row is removed only once the last
        // finalizer clears — for a placed VM, the `agent.absent` token the
        // observed-state report's confirmation of absence removes. So the
        // delete survives restarts on both sides. Unassigned VMs and offline
        // agents keep a direct path that force-clears that token: dead agents
        // must not make their VMs undeletable, and there is no agent to
        // confirm anything anyway.
        let vmID = try vm.requireID()
        let app = req.application
        let agentOnline: Bool
        if let hypervisorId = vm.hypervisorId {
            agentOnline = await app.agentService.agentIsOnline(agentId: hypervisorId)
        } else {
            agentOnline = false
        }

        // Offline/unassigned: nothing will ever confirm teardown, so clear the
        // agent's finalizer here — which reaps the row, since it is the only
        // participant. If the agent ever comes back still carrying the VM, its
        // observed-state report surfaces it as an orphan for operator attention.
        let strategy: ResourceMutation.Dispatch =
            agentOnline
            ? .stateSync
            : .directResolution { @Sendable db in
                if vm.hypervisorId != nil {
                    app.logger.warning(
                        "Deleting VM record without agent teardown; agent is offline",
                        metadata: ["strato.vm.id": .string(vmID.uuidString)])
                }
                let outcome: ResourceFinalizerService.ClearOutcome
                do {
                    outcome = try await ResourceFinalizerService.abandonOfflineVM(
                        vmID: vmID, on: db, app: app)
                } catch {
                    throw ResourceMutation.WorkError(
                        "Failed to delete VM record: \(error.localizedDescription)")
                }
                // Another participant still owes cleanup: the delete is under
                // way, not done, and the reap that finally removes the row is
                // what appends the terminal event a client is waiting for.
                if case .held(let remaining) = outcome {
                    app.logger.info(
                        "VM delete is waiting on finalizers other than the agent's",
                        metadata: [
                            "strato.vm.id": .string(vmID.uuidString),
                            "finalizers": .string(remaining.joined(separator: ",")),
                        ])
                }
                _ = outcome.isRemoved
            }

        let accepted = try await req.resourceMutation.accept(
            .delete, on: vm, actor: actor, dispatch: strategy,
            on: req.db, app: app,
            idempotencyResponseBody: { @Sendable vm, accepted, db in
                try await AcceptedMutation(
                    Self.detail(
                        for: vm, on: req, resolvingEnforcement: false, database: db),
                    accepted
                ).encodedBody()
            }
        ) { @Sendable db in
            // Stamp before the mark: `stampForDeletion` reads whether the VM
            // is already terminating, and re-stamping a second DELETE would
            // resurrect tokens their participants have already cleared.
            try await ResourceFinalizerService.stampForDeletion(vm, on: db)
            let bootVolumes = try await Volume.query(on: db)
                .filter(\.$vm.$id == vmID)
                .filter(\.$volumeType == .boot)
                .all()
            guard bootVolumes.count <= 1 else {
                throw Abort(
                    .internalServerError,
                    reason: "VM \(vmID) must have at most one managed boot volume during deletion")
            }
            // No boot volume is a delete that got past it: this one was
            // repeated, or a start had undone it halfway (STR-430). The
            // volume's reap can't clear the VM's token any more.
            vm.finalizers.removeAll { $0 == ResourceFinalizer.bootVolumeAbsent.rawValue }
            if let bootVolume = bootVolumes.first {
                vm.finalizers.append(ResourceFinalizer.bootVolumeAbsent.rawValue)
                if !bootVolume.isTerminating {
                    try await ResourceFinalizerService.stampForDeletion(bootVolume, on: db)
                    bootVolume.setDesiredStatus(.absent)
                    let expectedGeneration = bootVolume.generation
                    guard
                        case .applied = try await bootVolume.advanceDesiredStateGeneration(
                            expectedGeneration: expectedGeneration, on: db)
                    else {
                        throw ConvergenceWriteError.volumeGenerationChanged
                    }
                    try await bootVolume.save(on: db)
                    _ = try await ResourceEvent.record(
                        .delete,
                        resourceKind: .volume,
                        resourceID: try bootVolume.requireID(),
                        actor: actor,
                        on: db)
                }
            }
            vm.setDesiredStatus(.absent)
        }
        // The delete path skips the enforcement lookup: a client follows a
        // delete through the operations façade with `mutationId`, so nothing
        // reads this body beyond the id, and the VM may already be reaped.
        if let response = accepted.cachedResponse() { return response }
        return try await Self.acceptedResponse(
            for: vm, accepted, on: req, resolvingEnforcement: false)
    }

    func pause(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:pause")

        try vm.requireNotTerminating()
        guard vm.canPause else {
            throw Abort(.badRequest, reason: "VM cannot be paused in current state: \(vm.status.protocolValue)")
        }

        // No transitional status exists for pause; the VM stays `.running`
        // until the agent confirms, and the in-flight state is the gap between
        // `generation` and `observedGeneration` the conditions report.
        let accepted = try await req.resourceMutation.accept(
            .pause, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable _ in
            vm.setDesiredStatus(.paused)
        }

        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    func resume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:resume")

        try vm.requireNotTerminating()
        guard vm.canResume else {
            throw Abort(.badRequest, reason: "VM cannot be resumed in current state: \(vm.status.protocolValue)")
        }

        // Counterpart of pause: the VM stays `.paused` until the agent confirms.
        let accepted = try await req.resourceMutation.accept(
            .resume, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable _ in
            vm.setDesiredStatus(.running)
        }

        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    func status(req: Request) async throws -> VMDetailResponse {
        let vm = try await fetchVMWithAction(req: req, action: "vm:read")

        // The database row *is* the observed state: the owning agent's
        // periodic observed-state reports keep it fresh (issue #260), so no
        // agent round-trip happens here — which also makes this endpoint
        // replica-independent (issue #261). Returned as the DTO, not the
        // model: the raw `VM` encoding would expose fields that must stay
        // server-side (cloud-init user_data can carry secrets).
        return try await Self.detail(for: vm, on: req)
    }

    func start(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:start")

        try vm.requireNotTerminating()
        guard vm.canStart else {
            throw Abort(.badRequest, reason: "VM cannot be started in current state: \(vm.status.protocolValue)")
        }

        // A boot the network path can't complete is refused up front rather
        // than accepted as a 202 that never finishes: on an OVN host whose
        // site designates no network controller — or one whose controller is
        // long offline or came back unable to author (issue #833) — the VM's
        // logical switch is authored by nobody and the agent parks the workload
        // forever (issue #743). Placement guards the same condition at create
        // time; this catches a site that lost its controller since. Passing the
        // host lets `refusal` exempt the single-node site whose own node is the
        // offline controller: there the boot is simply waiting on that node to
        // come back, which is what desired state is for.
        let instant = try await ClusterClock.read(on: req.db)
        if let hypervisorId = vm.hypervisorId,
            let agentUUID = UUID(uuidString: hypervisorId),
            let agent = try await Agent.find(agentUUID, on: req.db),
            agent.supportsInterVMNetworking(at: instant)
        {
            let authority = try await SiteNetworkAuthority.resolve(
                forAgent: agent,
                offlineGrace: req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
                on: req.db)
            if let refusal = SiteNetworkAuthority.refusal(
                authority, host: agent,
                consequence: "this VM's network cannot be realized and it would never boot")
            {
                throw refusal
            }
        }

        // The desired status and generation bump are the mutation;
        // observed-state reports decide whether it converged (issue #260). No
        // transitional `.starting` is stored — in-flight state is the gap
        // between desired and observed.
        let accepted = try await req.resourceMutation.accept(
            .boot, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable _ in
            vm.setDesiredStatus(.running)
        }

        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    func stop(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:stop")

        try vm.requireNotTerminating()
        guard vm.canStop else {
            throw Abort(.badRequest, reason: "VM cannot be stopped in current state: \(vm.status.protocolValue)")
        }

        let accepted = try await req.resourceMutation.accept(
            .shutdown, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable _ in
            vm.setDesiredStatus(.shutdown)
        }

        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    func restart(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let vm = try await fetchVMWithAction(req: req, action: "vm:restart")

        try vm.requireNotTerminating()
        guard vm.isRunning else {
            throw Abort(.badRequest, reason: "VM must be running to restart. Current state: \(vm.status.protocolValue)")
        }

        // A reboot starts and ends `.running`, so `desiredStatus` cannot carry
        // it — which is why this was the last VM verb still dispatched as an
        // imperative RPC. It rides the sync as a *nonce* now (ADR 0001 stage 9,
        // STR-151): `requestReboot` bumps a monotonic counter the agent applies
        // once against its own durable record, and the generation bump beside it
        // carries the mutation through the same conditions, sweep and webhook
        // path as every other one. Strictly better than what it replaces — a
        // socket dropped mid-flight used to lose the reboot silently; the nonce
        // survives and converges.
        try await Self.requireEdgeNonceCapableAgent(vm.hypervisorId, app: req.application)

        let accepted = try await req.resourceMutation.accept(
            .reboot, on: vm, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable _ in
            vm.requestReboot()
        }

        return try await Self.acceptedResponse(for: vm, accepted, on: req)
    }

    /// Refuse an edge-nonce mutation that has no placed agent, or whose placed
    /// agent lacks the snapshot backend needed to converge it (STR-151).
    /// A restore needs the explicit capability — admitting one against a QEMU-less host
    /// surfaces as a `degraded` condition half an hour later instead of a `409`
    /// naming the remedy — while a restart needs no snapshot backend.
    ///
    /// Deliberately *not* checked: `status == .online`. The old
    /// `requireCapableAgent` preflight refused an offline agent because its RPC
    /// had nowhere to go; a nonce is desired state, so it converges when the
    /// agent comes back, exactly like start and stop.
    static func requireEdgeNonceCapableAgent(
        _ agentId: String?, requiring snapshotKind: SnapshotArtifactKind? = nil, app: Application
    ) async throws {
        guard let agentId else {
            throw Abort(.conflict, reason: "VM is not placed on any agent")
        }
        guard let agent = await app.agentService.getAgentInfo(agentId) else {
            throw Abort(.conflict, reason: "Agent '\(agentId)' is unknown")
        }
        if let snapshotKind {
            let instant = try await ClusterClock.read(on: app.db)
            if !agent.supportsSnapshotArtifact(snapshotKind, at: instant) {
                throw Abort(
                    .conflict,
                    reason:
                        "Agent '\(agentId)' cannot realize this request (the required snapshot backend "
                        + "is unavailable); place the VM on a host with a capable backend.")
            }
        }
    }

    static func requirePlacedAgentForNetworkHotplug(_ vm: VM, on db: any Database) async throws -> Agent {
        guard let agentID = vm.hypervisorId,
            let agentUUID = UUID(uuidString: agentID),
            let agent = try await Agent.find(agentUUID, on: db)
        else {
            throw Abort(.conflict, reason: "The VM must be placed on an agent before its interfaces can change")
        }
        return agent
    }

    /// A post-create NIC cannot receive the static guest configuration that
    /// QEMU VMs get from their immutable cloud-init seed at creation. Refuse
    /// the mutation before allocating an address or reporting it as accepted;
    /// the agent repeats this check as a defense against legacy or directly
    /// authored desired state.
    static func requireDHCPNetworkForHotplug(_ network: LogicalNetwork) throws {
        guard network.dhcpEnabled else {
            throw Abort(
                .conflict,
                reason: "Network '\(network.name)' has DHCP disabled and requires static guest configuration, "
                    + "which cannot be added after VM creation. Use a DHCP-enabled network or recreate the VM "
                    + "with this interface.")
        }
    }

    static func loadInterfaces(for vm: VM, on db: any Database) async throws {
        try await vm.$networkInterfaces.load(on: db)
        for interface in vm.networkInterfaces {
            try await interface.$addresses.load(on: db)
            try await interface.$observedAddresses.load(on: db)
            try await interface.$logicalNetwork.load(on: db)
            try await interface.$securityGroupMemberships.load(on: db)
        }
    }
}
