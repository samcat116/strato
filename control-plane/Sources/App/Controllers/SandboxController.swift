import Fluent
import Foundation
import Vapor
import StratoShared

/// `/api/sandboxes`: the API surface for OCI-image Firecracker microVMs
/// (issue #413). Deliberately parallel to `VMController` — same 202-Accepted
/// async-operation pattern (issue #412), same desired-state mutation contract —
/// but its own resource: sandboxes have no volumes, consoles, or hypervisor
/// choice, and reference images by OCI ref rather than the `Image` model.
struct SandboxController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let sandboxes = routes.grouped("api", "sandboxes")
        sandboxes.get(use: index)
        sandboxes.post(use: create).supportsIdempotency()
        sandboxes.group(":sandboxID") { sandbox in
            sandbox.get(use: show)
            sandbox.put(use: update)
            sandbox.put("certificate-issuance", use: setCertificateIssuance)
            sandbox.delete(use: delete).supportsIdempotency()
            sandbox.post("start", use: start).supportsIdempotency()
            sandbox.post("stop", use: stop).supportsIdempotency()
            sandbox.post("restart", use: restart).supportsIdempotency()
            sandbox.get("status", use: status)
            sandbox.get("operations", use: listOperations)
            sandbox.post("exec", use: exec)
            sandbox.post("exec", "run", use: runExec)
            // Handlers live in SandboxFileController.swift.
            sandbox.on(.PUT, "files", body: .stream, use: uploadFiles)
            sandbox.get("files", use: downloadFiles)
            // Snapshots / checkpoint-resume (issue #426); handlers live in
            // SandboxSnapshotController.swift.
            sandbox.post("snapshots", use: createSnapshot).supportsIdempotency()
            sandbox.get("snapshots", use: listSnapshots)
            sandbox.group("snapshots", ":snapshotID") { snapshot in
                snapshot.put(use: updateSnapshot)
                snapshot.delete(use: deleteSnapshot).supportsIdempotency()
                snapshot.post("restore", use: restoreSnapshot).supportsIdempotency()
                snapshot.post("fork", use: forkSnapshot).supportsIdempotency()
                // Snapshot mobility (issue #428); handlers live in
                // SandboxSnapshotTransferController.swift. The artifact
                // routes are signed agent routes (streamed bodies, no
                // session — see the AuthorizationMiddleware carve-out).
                snapshot.post("export", use: exportSnapshot).supportsIdempotency()
                snapshot.on(.PUT, "artifacts", ":artifactKind", body: .stream, use: uploadSnapshotArtifact)
                snapshot.get("artifacts", ":artifactKind", use: downloadSnapshotArtifact)
            }
        }
    }

    // MARK: - Async operation plumbing

    /// The `202` body every accepted sandbox lifecycle mutation answers with
    /// (STR-147) — the sandbox as the mutation left it, plus the generation its
    /// `conditions.observedGeneration` has to reach. Sandbox counterpart of
    /// `VMController.acceptedResponse`.
    /// Internal, not private: the snapshot handlers in
    /// `SandboxSnapshotController.swift` extend this same type from another file
    /// and answer a restore with the sandbox's own accepted-mutation shape
    /// (STR-151).
    static func acceptedResponse(
        for sandbox: Sandbox, _ accepted: ResourceMutation.Accepted, on req: Request
    ) async throws -> Response {
        return try AcceptedMutation(await detailResponse(for: sandbox, on: req), accepted).acceptedResponse()
    }

    // MARK: - Reads

    /// GET /api/sandboxes
    /// Query params: organization_id (optional) — narrows to one org's hierarchy;
    /// limit/offset (optional) — select the page.
    func index(req: Request) async throws -> PagedResponse<SandboxDetailResponse> {
        let paging = try ListPaging.decode(from: req)
        // Any authenticated principal, as in VMController.index — which
        // sandboxes it may see is the `canFilter` answer below (issue #495).
        _ = try req.requireActingPrincipal()

        // Scoped through the sandbox's project, as in VMController.index.
        var query = try Sandbox.query(on: req.db)
            .filter(req.metadataFilters())
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
        if let orgFilter = try await OrganizationAccessService.organizationListFilter(on: req) {
            let projectIDs = try await orgFilter.projectIDs(on: req.db)
            if projectIDs.isEmpty {
                return PagedResponse(items: [], total: 0, limit: paging.limit, offset: paging.offset)
            }
            query = query.filter(\.$project.$id ~~ projectIDs)
        }

        let ids = try await query.all(\.$id).compactMap { $0 }
        let readable = try await req.canFilter("sandbox:read", on: ids.map { IAMNode(type: .sandbox, id: $0) })
        let visibleIDs = ids.filter { readable.contains(IAMNode(type: .sandbox, id: $0)) }
        let selected = paging.slice(visibleIDs)
        guard !selected.isEmpty else {
            return PagedResponse(items: [], total: visibleIDs.count, limit: paging.limit, offset: paging.offset)
        }
        let visible = try await Sandbox.query(on: req.db)
            .filter(\.$id ~~ selected)
            .with(\.$networkInterfaces) {
                $0.with(\.$securityGroupMemberships).with(\.$addresses).with(\.$logicalNetwork)
            }
            .sort(\.$createdAt, .descending).sort(\.$id, .descending)
            .all()
        // Batched, like the VM list: since STR-103 the enforcement verdict reads
        // the host row (it needs the sandbox-networking capability), so a
        // per-row call would be one query per sandbox plus a site lookup each.
        let enforcedBySandbox = try await SecurityGroupService.enforcementBySandbox(
            visible,
            offlineGrace: req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
            on: req.db)
        // One batched lookup for the page, never one per sandbox.
        let identities = try await GuestIdentity.registrations(
            forSandboxes: visible.compactMap(\.id), on: req.db)
        let showingValues = try await Self.showingEnvironmentValues(visible, on: req, database: req.db)
        let items = visible.map { sandbox in
            SandboxDetailResponse(
                from: sandbox,
                showsEnvironmentValues: sandbox.id.map(showingValues.contains) ?? false,
                securityGroupsEnforced: sandbox.id.flatMap { enforcedBySandbox[$0] },
                spiffeId: sandbox.id.flatMap { identities[$0]?.spiffeID },
                certificateSpiffeId: sandbox.id.flatMap { identities[$0]?.certificateSPIFFEID })
        }
        return PagedResponse(items: items, total: visibleIDs.count, limit: paging.limit, offset: paging.offset)
    }

    /// Fetch a sandbox by its :sandboxID route parameter and enforce a
    /// permission on it.
    func fetchSandboxWithAction(req: Request, action: String) async throws -> Sandbox {
        let sandboxID = try req.requireUUIDParameter("sandboxID", reason: "Invalid sandbox ID")

        return try await req.authorizedSandbox(sandboxID, action: action)
    }

    /// Loads the NIC and everything the response reports about it: its
    /// addresses, its logical network (for the display name), and its
    /// security-group memberships. Without this `securityGroupIds` is nil,
    /// which reads as "no NIC" — so every handler that returns a detail
    /// response calls it.
    private static func loadNICDetail(_ sandbox: Sandbox, on db: Database) async throws {
        try await sandbox.$networkInterfaces.load(on: db)
        for interface in sandbox.networkInterfaces {
            try await interface.$securityGroupMemberships.load(on: db)
            try await interface.$addresses.load(on: db)
            try await interface.$logicalNetwork.load(on: db)
        }
    }

    /// The sandboxes whose environment values the caller may see: those they may
    /// run commands in.
    ///
    /// Asks on `database`, since a new sandbox is only visible in the
    /// transaction that creates it.
    private static func showingEnvironmentValues(
        _ sandboxes: [Sandbox], on req: Request, database: any Database
    ) async throws -> Set<UUID> {
        let nodes = sandboxes.filter { !$0.env.isEmpty }.compactMap(\.id).map { IAMNode(type: .sandbox, id: $0) }
        guard !nodes.isEmpty else { return [] }
        let decisions = try await IAMAuthorizer.authorize(
            principal: req.requireActingPrincipal(), action: "sandbox:exec", nodes: nodes,
            context: IAMCheckContext(path: req.url.path, method: req.method.rawValue, requestID: req.id),
            state: req.iamAuthState, cache: req.iamCache, app: req.application, db: database)
        return Set(decisions.filter(\.value.allowed).map(\.key.id))
    }

    /// The detail response for one sandbox, with its NIC loaded and its
    /// enforcement verdict resolved. Single-sandbox only — the list path uses
    /// `enforcementBySandbox`, which memoizes the host and site lookups this
    /// makes per call.
    static func detailResponse(
        for sandbox: Sandbox, on req: Request, database: (any Database)? = nil
    ) async throws
        -> SandboxDetailResponse
    {
        let database = database ?? req.db
        try await loadNICDetail(sandbox, on: database)
        let identity = try await GuestIdentity.registration(forSandbox: sandbox.requireID(), on: database)
        let showsValues = try await !showingEnvironmentValues([sandbox], on: req, database: database).isEmpty
        return SandboxDetailResponse(
            from: sandbox,
            showsEnvironmentValues: showsValues,
            securityGroupsEnforced: try await SecurityGroupService.sandboxEnforcement(
                for: sandbox,
                offlineGrace: req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
                on: database),
            spiffeId: identity?.spiffeID,
            certificateSpiffeId: identity?.certificateSPIFFEID)
    }

    func show(req: Request) async throws -> SandboxDetailResponse {
        _ = try req.requireActingPrincipal()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:read")
        return try await Self.detailResponse(for: sandbox, on: req)
    }

    func status(req: Request) async throws -> SandboxDetailResponse {
        _ = try req.requireActingPrincipal()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:read")

        // The database row *is* the observed state: the owning agent's
        // periodic observed-state reports keep it fresh, so no agent
        // round-trip happens here (replica-independent, like VMs).
        return try await Self.detailResponse(for: sandbox, on: req)
    }

    func listOperations(req: Request) async throws -> [OperationResponse] {
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:read")
        let sandboxID = try sandbox.requireID()

        let limit = try req.intQuery("limit", default: 20, in: 1...100)

        return try await OperationFacade.history(
            resourceKind: .sandbox, resourceID: sandboxID, limit: limit, on: req.db)
    }

    // MARK: - Create

    func create(req: Request) async throws -> Response {
        try await SandboxCreationWorkflow.create(req: req)
    }
    /// Allocates and persists the sandbox's single NIC (issue #416), reusing the
    /// VM NIC's MAC generation and IPAM. Must run inside the create transaction
    /// so the address is reserved before the `202` returns and before placement.
    ///
    /// A named network is resolved within the sandbox's own project, exactly as
    /// VM create resolves it (issue #765). Naming none is not an error the way
    /// it is for a VM — the sandbox is simply created **with no NIC**, except
    /// for a fork, whose caller passes the source's network here because the
    /// restore cannot drop the checkpointed device (STR-104). The NIC
    /// pins where the sandbox can be placed: since STR-103 a NIC constrains the
    /// sandbox to a host that advertises sandbox networking (and, if the network
    /// is site-pinned, to that site), and placement is refused rather than
    /// degraded when none is available. Refusing the create for naming *no*
    /// network, or silently picking one on the caller's behalf, would both be
    /// worse than reserving nothing.
    ///
    /// The NIC joins its security groups here too (STR-34, STR-102), the
    /// project's default when the caller named none — the same ≥1-group
    /// invariant VM create establishes, and the reason a sandbox is never even
    /// briefly unfiltered once its port does exist: the memberships are written
    /// in this same transaction, long before the sandbox is placeable, so the
    /// agent's port create has them in hand and joins the drop group before the
    /// veth goes live. Conditional on a NIC existing, unlike the VM path: a
    /// network-less sandbox has nothing to attach groups to.
    static func attachNIC(
        to sandboxID: UUID, projectID: UUID, requestedNetworkID: UUID?, requestedNetworkName: String?,
        securityGroupIDs: [UUID], on db: Database
    ) async throws {
        guard requestedNetworkID != nil || requestedNetworkName != nil else { return }

        let logicalNetwork = try await LogicalNetworkService.resolveForWorkloadCreate(
            requestedID: requestedNetworkID,
            requestedName: requestedNetworkName,
            projectID: projectID,
            on: db
        )
        let logicalNetworkID = try logicalNetwork.requireID()
        let allocation = try await IPAMService.allocateIP(for: logicalNetwork, on: db)
        // The NIC gets an address of each family that the network has.
        let allocation6 = try await IPAMService.allocateIPv6(for: logicalNetwork, on: db)

        let interfaceID = UUID()
        let macAddress = try await MACAllocator.allocate(
            for: .sandboxInterface, ownerID: interfaceID, on: db)
        let networkInterface = SandboxNetworkInterface(
            id: interfaceID,
            sandboxID: sandboxID,
            logicalNetworkID: logicalNetworkID,
            macAddress: macAddress.description
        )
        try await networkInterface.save(on: db)

        let groupIDs: [UUID]
        if securityGroupIDs.isEmpty {
            groupIDs = [try await SecurityGroupService.ensureDefaultGroup(projectID: projectID, on: db).requireID()]
        } else {
            groupIDs = securityGroupIDs
        }
        for groupID in groupIDs {
            try await SandboxInterfaceSecurityGroup(interfaceID: interfaceID, securityGroupID: groupID)
                .save(on: db)
        }

        if let allocation {
            let address = SandboxInterfaceAddress(
                interfaceID: interfaceID,
                logicalNetworkID: logicalNetworkID,
                family: .ipv4,
                address: allocation.ipAddress,
                prefixLength: allocation.prefixLength,
                gateway: allocation.gateway
            )
            try await address.save(on: db)
        }
        if let allocation6 {
            let address6 = SandboxInterfaceAddress(
                interfaceID: interfaceID,
                logicalNetworkID: logicalNetworkID,
                family: .ipv6,
                address: allocation6.ipAddress,
                prefixLength: allocation6.prefixLength,
                gateway: allocation6.gateway
            )
            try await address6.save(on: db)
        }
    }

    // MARK: - Update

    func update(req: Request) async throws -> SandboxDetailResponse {
        _ = try req.requireActingPrincipal()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:update")

        struct UpdateSandboxRequest: Content, ValidatedRequestBody {
            var name: String?
            let ttlSeconds: Int?
            let labels: [String: String]?
            let annotations: [String: String]?

            mutating func validate() throws {
                name = try Validate.name(name)
                try Validate.labels(labels, annotations: annotations)
            }
        }

        let updateRequest = try req.content.decodeValidated(UpdateSandboxRequest.self)
        let labels = try await req.authorizedLabelChange(
            updateRequest.labels, of: sandbox, at: IAMNode(type: .sandbox, id: sandbox.requireID()))

        try await req.db.transaction { db in
            guard try await sandbox.lockAndRefresh(on: db), sandbox.desiredStatus != .absent else {
                throw Abort(.conflict, reason: "Sandbox is being deleted")
            }
            if let name = updateRequest.name {
                sandbox.name = name
            }
            if let annotations = updateRequest.annotations { sandbox.annotations = annotations }
            if let ttl = updateRequest.ttlSeconds {
                guard ttl > 0 else {
                    throw Abort(.badRequest, reason: "'ttlSeconds' must be positive")
                }
                sandbox.ttlSeconds = ttl
            }

            try await SandboxIdleFenceService.cancelForUserActivity(sandbox, on: db)
            SandboxActivityService.touch(sandbox, at: try await ClusterClock.read(on: db))
            try await sandbox.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
        }
        return try await Self.detailResponse(for: sandbox, on: req)
    }

    /// Turn the sandbox's X.509 certificates on or off (STR-167). The VM
    /// handler's twin.
    func setCertificateIssuance(req: Request) async throws -> SandboxDetailResponse {
        _ = try req.requireActingPrincipal()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:update")
        let sandboxID = try sandbox.requireID()
        let enabled = try req.content.decode(GuestCertificateIssuanceRequest.self).enabled
        let trustDomain =
            enabled
            ? try await GuestCertificatePolicy.trustDomain(forProject: sandbox.$project.id, req: req)
            : nil

        let changed = try await req.db.transaction { db -> GuestIdentityAudit.Subject? in
            guard try await sandbox.lockAndRefresh(on: db), sandbox.desiredStatus != .absent else {
                throw Abort(.conflict, reason: "Sandbox is being deleted")
            }
            guard
                let registration = try await WorkloadRegistration.query(on: db)
                    .filter(\.$sandbox.$id == sandboxID).first()
            else { throw Abort(.conflict, reason: "This sandbox's identity has been revoked") }
            guard try await registration.setCertificateIssuance(inTrustDomain: trustDomain, on: db) else {
                return nil
            }
            return try await GuestIdentityAudit.Subject(
                .init(sandbox), spiffeID: registration.certificateSPIFFEID, on: db)
        }
        if let changed {
            await GuestIdentityAudit.issuanceChanged(to: enabled, for: changed, req: req)
        }
        if let agentID = sandbox.hypervisorId {
            await req.application.agentService.ringDesiredStateDoorbell(agentId: agentID)
        }
        return try await Self.detailResponse(for: sandbox, on: req)
    }

    // MARK: - Lifecycle

    func start(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:start")

        try sandbox.requireNotTerminating()
        guard sandbox.canStart else {
            throw Abort(
                .badRequest, reason: "Sandbox cannot be started in current state: \(sandbox.status.protocolValue)")
        }

        let accepted = try await req.resourceMutation.accept(
            .boot, on: sandbox, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            try await SandboxSuspensionService.admitWake(sandbox, on: db)
            sandbox.setDesiredStatus(.running)
        }

        return try await Self.acceptedResponse(for: sandbox, accepted, on: req)
    }

    func stop(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:stop")

        try sandbox.requireNotTerminating()
        guard sandbox.canStop else {
            throw Abort(
                .badRequest, reason: "Sandbox cannot be stopped in current state: \(sandbox.status.protocolValue)")
        }

        // `suspend` omitted (or no body): suspend when this sandbox can be
        // checkpointed, otherwise pause. `true` requires suspension and refuses
        // when it can't be admitted; `false` always pauses.
        struct StopRequest: Content { let suspend: Bool? }
        let requested =
            (req.body.data?.readableBytes ?? 0) == 0 ? nil : try req.content.decode(StopRequest.self).suspend
        let accepted = try await req.resourceMutation.accept(
            .shutdown, on: sandbox, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            sandbox.suspensionAfterSnapshotId = nil
            sandbox.withdrawFailedRestore()
            switch requested {
            case true?:
                try await SandboxSuspensionService.admitSuspension(sandbox, on: db)
                sandbox.setDesiredStatus(.suspended)
            case false?:
                sandbox.setDesiredStatus(.stopped)
            case nil:
                let suspended = try await SandboxSuspensionService.admitSuspensionIfPossible(sandbox, on: db)
                sandbox.setDesiredStatus(suspended ? .suspended : .stopped)
            }
        }

        return try await Self.acceptedResponse(for: sandbox, accepted, on: req)
    }

    func restart(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:restart")

        try sandbox.requireNotTerminating()
        guard sandbox.isRunning else {
            throw Abort(
                .badRequest,
                reason: "Sandbox must be running to restart. Current state: \(sandbox.status.protocolValue)")
        }

        // Restart is expressed as a fresh desired-running generation: the
        // generation bump is what obliges the agent to act (there is no
        // imperative sandbox reboot message on the wire). The agent-side
        // interpretation lands with the sandbox runtime (issue #421); until an
        // agent acknowledges the new generation the sandbox reads as
        // unconverged and the convergence deadline backstops it. Unlike the
        // VM's reboot — an imperative RPC with no generation to converge on,
        // and so still an operation until STR-151 — this one already rides the
        // desired-state sync, which is why it converts with the rest.
        let accepted = try await req.resourceMutation.accept(
            .reboot, on: sandbox, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            sandbox.withdrawFailedRestore()
            try await SandboxSuspensionService.admitWake(sandbox, on: db)
            sandbox.setDesiredStatus(.running)
        }

        return try await Self.acceptedResponse(for: sandbox, accepted, on: req)
    }

    // MARK: - Exec (issue #423)

    /// `POST /api/sandboxes/:id/exec`: mint an exec session inside a running
    /// sandbox. Returns `201 Created` with the session id and the WebSocket
    /// attach path; the actual exec starts when the browser attaches.
    ///
    /// Any control-plane replica can serve the mint and the attach (STR-316).
    func exec(req: Request) async throws -> Response {
        let session: GuestExecSessionManager.PendingExecSession
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:exec")
        switch try await admitExec(
            try req.content.decode(GuestExecRequest.self), in: sandbox, route: "exec", on: req)
        {
        case .waking(let response): return response
        case .admitted(let admitted): session = admitted
        }
        await req.guestExecSessionManager.sharePendingSession(session)

        let response = Response(status: .created)
        try response.content.encode(
            GuestExecSessionResponse(
                sessionId: session.sessionId,
                websocketPath: "/api/sandboxes/\(session.resourceId)/exec/\(session.sessionId)/attach",
                expiresAt: session.expiresAt,
                outputMode: session.outputMode
            ))
        return response
    }

    /// `POST /api/sandboxes/:id/exec/run`: run a command to its end and return
    /// its output and exit code (STR-315).
    ///
    /// Too much output or too much time is an answer, not an error: the caller
    /// gets what the command printed, with `truncated` or `timedOut` set.
    func runExec(req: Request) async throws -> Response {
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:exec")
        let run = try req.content.decode(GuestExecRunRequest.self)
        try run.validate()
        let session: GuestExecSessionManager.PendingExecSession
        switch try await admitExec(run.session, in: sandbox, route: "exec/run", on: req) {
        case .waking(let response): return response
        case .admitted(let admitted): session = admitted
        }

        let result: GuestExecSessionManager.RunResult
        do {
            result = try await req.guestExecSessionManager.run(
                session, timeout: .seconds(run.timeoutSeconds ?? GuestExecRunRequest.defaultTimeoutSeconds),
                outputLimit: run.maxOutputBytes ?? GuestExecRunRequest.maxOutputBytes)
        } catch GuestExecSessionError.capacityExceeded {
            throw Abort(
                .serviceUnavailable, reason: GuestExecSessionError.capacityExceeded.localizedDescription)
        } catch GuestExecSessionManager.RunError.notStarted(let reason) {
            throw Abort(.badGateway, reason: "The command did not start: \(reason)")
        } catch GuestExecSessionManager.RunError.interrupted(let reason) {
            throw Abort(.badGateway, reason: "The command may have run, but its result was lost: \(reason)")
        }

        let response = Response(status: .ok)
        try response.content.encode(
            GuestExecRunResponse(
                sessionId: session.sessionId,
                stdout: String(decoding: result.output.stdout, as: UTF8.self),
                stderr: String(decoding: result.output.stderr, as: UTF8.self),
                exitCode: result.exitCode, truncated: result.output.truncated, timedOut: result.exitCode == nil))
        return response
    }

    private enum ExecAdmission {
        case admitted(GuestExecSessionManager.PendingExecSession)
        /// The sandbox was suspended. It is waking up, and the caller retries.
        case waking(Response)
    }

    /// Check that this command can run in this sandbox now, and
    /// reserve the sandbox's activity for it. Every way to exec goes through here.
    /// The caller has checked `sandbox:exec` on `sandbox`.
    private func admitExec(
        _ execRequest: GuestExecRequest, in sandbox: Sandbox, route: String, on req: Request
    ) async throws -> ExecAdmission {
        let caller = try req.requireActingPrincipal()
        try execRequest.validate()

        let sandboxID = try sandbox.requireID()
        let env = sandbox.execEnvironment(overlaying: execRequest.env)
        try Validate.guestExecFrame(
            command: execRequest.command, env: env, workingDir: execRequest.workingDir,
            tty: execRequest.tty ?? false, rows: execRequest.rows, cols: execRequest.cols)

        if sandbox.status == .suspended || sandbox.desiredStatus == .suspended {
            let accepted = try await req.resourceMutation.accept(
                .boot, on: sandbox, actor: MutationActor(principal: caller), dispatch: .stateSync,
                on: req.db, app: req.application
            ) { @Sendable db in
                try await SandboxSuspensionService.admitWake(sandbox, on: db)
                sandbox.setDesiredStatus(.running)
            }
            // No session is minted until a healthy restored guest is observed.
            // The existing accepted-mutation contract provides a durable retry point.
            return .waking(try await Self.acceptedResponse(for: sandbox, accepted, on: req))
        }
        guard sandbox.isRunning else {
            throw Abort(
                .badRequest,
                reason: "Sandbox must be running to exec. Current state: \(sandbox.status.protocolValue)")
        }

        guard let agentIdString = sandbox.hypervisorId,
            let agentId = UUID(uuidString: agentIdString)
        else {
            throw Abort(.conflict, reason: "Sandbox is not placed on any agent")
        }

        guard let agent = try await Agent.find(agentId, on: req.db) else {
            throw Abort(.internalServerError, reason: "Agent not found for sandbox")
        }

        // Any replica can serve this: `AgentSessionRelay` reaches the agent
        // through whichever one holds its socket.
        guard await req.application.agentSessionRelay.canReach(agentKey: agent.identity.key) else {
            throw Abort(
                .serviceUnavailable, reason: "Agent '\(agent.name)' is not connected to the control plane")
        }

        let sessionID = UUID()
        let admittedAt = try await SandboxActivityService.admitPending(
            id: sandboxID, sessionID: sessionID, agentID: agentId, agentKey: agent.identity.key, on: req.db)
        let auditContext = await GuestExecutionAudit.makeContext(
            resource: .sandbox, resourceID: sandboxID, projectID: sandbox.$project.id,
            correlationID: sessionID.uuidString, argv: execRequest.command, on: req)
        await req.audit.recordFailOpen(GuestExecutionAudit.makeExecRequestedRecord(auditContext, route: route))
        return .admitted(
            req.guestExecSessionManager.createPendingSession(
                sessionId: sessionID.uuidString,
                resourceKind: .sandbox,
                resourceId: sandboxID.uuidString,
                agentKey: agent.identity.key,
                ownerID: caller.id,
                command: execRequest.command,
                env: env,
                workingDir: execRequest.workingDir,
                tty: execRequest.tty ?? false,
                rows: execRequest.rows,
                cols: execRequest.cols,
                outputMode: execRequest.outputMode ?? .raw,
                auditContext: auditContext,
                now: admittedAt
            ))
    }

    // MARK: - Delete

    func delete(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:delete")

        // Deletion via state sync, exactly like VMs: desired becomes
        // `.absent`, the sandbox is stamped with the finalizers its teardown
        // owes, the agent tears the sandbox down on its next sync, and the row
        // is removed only once the last finalizer clears. Unplaced sandboxes
        // and offline agents keep a direct path.
        let sandboxID = try sandbox.requireID()
        let app = req.application
        let agentOnline: Bool
        if let hypervisorId = sandbox.hypervisorId {
            agentOnline = await app.agentService.agentIsOnline(agentId: hypervisorId)
        } else {
            agentOnline = false
        }

        let strategy: ResourceMutation.Dispatch =
            agentOnline
            ? .stateSync
            : .directResolution { @Sendable db in
                _ = try await Self.performDirectDeletion(sandbox: sandbox, on: db, app: app)
            }

        let accepted = try await req.resourceMutation.accept(
            .delete, on: sandbox, actor: actor, dispatch: strategy,
            on: req.db, app: app,
            idempotencyResponseBody: { @Sendable sandbox, accepted, db in
                try await AcceptedMutation(
                    Self.detailResponse(for: sandbox, on: req, database: db), accepted
                ).encodedBody()
            }
        ) { @Sendable db in
            try await Self.requireSnapshotLineageDeletable(for: sandboxID, on: db)
            // Stamp before the mark — see the VM delete path for why.
            try await ResourceFinalizerService.stampForDeletion(sandbox, on: db)
            sandbox.setDesiredStatus(.absent)
        }
        if let response = accepted.cachedResponse() { return response }
        return try await Self.acceptedResponse(for: sandbox, accepted, on: req)
    }

    /// The direct-removal work for a sandbox whose agent is gone (never placed,
    /// or offline cluster-wide) or that is being expired: nothing will ever
    /// confirm teardown, so the agent's finalizer is force-cleared, which reaps
    /// the row (exported snapshot objects, bindings, record, quota) since it is
    /// the only participant today. Returns whether the row is gone — false when
    /// another participant still holds a finalizer, in which case the delete is
    /// under way rather than done and the reap that eventually removes the row
    /// is what appends the terminal event. Wrapped by `ResourceMutation`'s
    /// `.directResolution` dispatch. If the agent ever comes back still
    /// carrying the sandbox, its observed-state report surfaces it for operator
    /// attention.
    ///
    /// Internal rather than private because the expiry sweep (issue #424)
    /// deletes down this same path, so a TTL-driven deletion releases quota
    /// exactly like a user-initiated one.
    @discardableResult
    static func performDirectDeletion(
        sandbox: Sandbox, on db: any Database, app: Application
    ) async throws -> Bool {
        let sandboxID = try sandbox.requireID()
        if sandbox.hypervisorId != nil {
            app.logger.warning(
                "Deleting sandbox record without agent teardown; agent is offline",
                metadata: ["strato.sandbox.id": .string(sandboxID.uuidString)])
        }

        let outcome: ResourceFinalizerService.ClearOutcome
        do {
            outcome = try await ResourceFinalizerService.clear(
                .agentAbsent, from: sandbox, on: db, app: app)
        } catch {
            throw ResourceMutation.WorkError(
                "Failed to delete sandbox record: \(error.localizedDescription)")
        }
        // Another participant still owes cleanup: the delete is under way, not
        // done, so nothing terminal is recorded here.
        if case .held(let remaining) = outcome {
            app.logger.info(
                "Sandbox delete is waiting on finalizers other than the agent's",
                metadata: [
                    "strato.sandbox.id": .string(sandboxID.uuidString),
                    "finalizers": .string(remaining.joined(separator: ",")),
                ])
        }
        return outcome.isRemoved
    }
}
