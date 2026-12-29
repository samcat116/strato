import Fluent
import Foundation
import Vapor
import StratoShared

/// Owns sandbox creation and fork admission as one use case. The controller
/// remains responsible only for HTTP routing while this workflow coordinates
/// validation, quota reservation, transactional persistence, and placement.
enum SandboxCreationWorkflow {
    static func create(req: Request) async throws -> Response {
        struct CreateSandboxRequest: Content, ValidatedRequestBody {
            let resourceClass: WorkloadResourceClassReference?
            var name: String
            /// OCI image reference, e.g. `ghcr.io/acme/worker:v3`.
            let image: String?
            /// Ready sandbox snapshot to restore into a new identity (issue
            /// #427). Mutually exclusive with image/machine/process fields.
            let restoreFrom: UUID?
            /// Required by project resolution; optional at decode time so the API can
            /// return a useful error.
            let projectId: UUID?
            let environment: String?
            let cpus: Int?
            /// Guest memory in bytes.
            let memory: Int64?
            /// Root disk size in bytes, image included.
            let disk: Int64?
            let entrypoint: [String]?
            let cmd: [String]?
            let env: [String: String]?
            let workingDir: String?
            let ttlSeconds: Int?
            /// Firecracker CPU template (issue #428), decided here — at
            /// create time — because it is baked into every checkpoint's
            /// guest state: templated snapshots restore on any same-arch
            /// host, un-templated ones only on identical CPU models.
            let cpuTemplate: String?
            /// Logical network for the sandbox's NIC, within its own project
            /// (issue #765). Mutually exclusive with `networkName`; omitting
            /// both means no NIC, and a NIC is still a control-plane address
            /// reservation only until STR-103 (see `attachNIC`).
            let networkId: UUID?
            let networkName: String?
            /// Security groups for the sandbox's NIC (STR-34, STR-102).
            /// Omitted means the project's default group — never "no groups".
            /// Only meaningful alongside a network, since without one there is
            /// no NIC to attach them to.
            let securityGroupIds: [UUID]?
            /// Start the sandbox as part of the create, so its agent boots it
            /// in the pass that creates it instead of waiting for a `start`.
            let start: Bool?
            /// Omitted for a fork takes the snapshot's.
            let labels: [String: String]?
            let annotations: [String: String]?

            mutating func validate() throws {
                name = try Validate.name(name)
                try Validate.labels(labels, annotations: annotations)
                try Validate.text(image, "image", max: Self.maxImageReferenceLength)
                try Validate.text(cpuTemplate, "cpuTemplate", max: Validate.nameLength)
                try Validate.text(workingDir, "workingDir")
                // The process fields ride the desired-state sync to the agent
                // and become the guest's argv and environment, so they get the
                // same treatment as the names — bounded in cardinality *and*
                // per element, since either dimension alone leaves the total
                // open-ended.
                try Validate.stringList(entrypoint, "entrypoint", maxEntries: Self.maxProcessArguments)
                try Validate.stringList(cmd, "cmd", maxEntries: Self.maxProcessArguments)
                try Validate.stringMap(
                    env, "env", maxEntries: SandboxCreationWorkflow.maxEnvironmentVariables)
                try SandboxCreationWorkflow.validateProcessConfigurationSize(
                    entrypoint: entrypoint, cmd: cmd, env: env)
                try Validate.list(securityGroupIds, "securityGroupIds", max: SecurityGroup.maxGroupsPerNIC)
            }

            /// An OCI reference is bounded by its own spec well below this —
            /// 255 for a repository path, 128 for a tag, plus a registry host
            /// and an optional digest — so this refuses only what no registry
            /// could resolve anyway.
            static let maxImageReferenceLength = 512

            /// Generous enough that no real entrypoint or environment hits
            /// them, small enough that one create cannot hand an agent an
            /// unbounded argv.
            static let maxProcessArguments = 256
        }

        let createRequest = try req.content.decodeValidated(CreateSandboxRequest.self)
        let forkSource: ForkSource?
        if let snapshotID = createRequest.restoreFrom {
            guard createRequest.image == nil, createRequest.cpus == nil, createRequest.memory == nil,
                createRequest.disk == nil, createRequest.entrypoint == nil, createRequest.cmd == nil,
                createRequest.workingDir == nil, createRequest.cpuTemplate == nil
            else {
                throw Abort(
                    .badRequest,
                    reason:
                        "'restoreFrom' cannot be combined with image, CPU, memory, disk, or process overrides other than 'env'; a fork preserves the checkpointed machine shape"
                )
            }
            guard createRequest.start != false else {
                throw Abort(
                    .badRequest,
                    reason: "'start' cannot be false with 'restoreFrom'; a fork resumes the checkpointed guest")
            }
            forkSource = try await resolveForkSource(
                snapshotID: snapshotID,
                namesNetwork: createRequest.networkId != nil || createRequest.networkName != nil,
                req: req)
        } else {
            forkSource = nil
            let imageRef = createRequest.image?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !imageRef.isEmpty else {
                throw Abort(
                    .badRequest,
                    reason: "Exactly one of 'image' or 'restoreFrom' must be provided")
            }
        }

        // Resolve the target project and environment, mirroring VM creation via
        // the shared `req.resolveProjectForCreate` helper (issue #675).
        let (project, environment) = try await req.resolveProjectForCreate(
            requestedProjectId: createRequest.projectId,
            requestedEnvironment: createRequest.environment,
            action: "sandbox:create",
            resourceKind: "sandboxes"
        )
        let projectId = try project.requireID()
        // Creating a sandbox running takes the permission to start one: a role,
        // credential or guardrail that refuses starts must refuse this too.
        if forkSource == nil, createRequest.start == true {
            guard try await req.can("sandbox:start", on: IAMNode(type: .project, id: projectId)) else {
                throw Abort(
                    .forbidden,
                    reason: "You don't have permission to start sandboxes in this project. Create it without 'start'.")
            }
        }
        let resourceClass = try await WorkloadResourceClassService.resolve(
            createRequest.resourceClass, project: project, req: req)

        let network = try await resolveNetwork(
            forkSource: forkSource, projectID: projectId,
            networkID: createRequest.networkId, networkName: createRequest.networkName,
            securityGroupIDs: createRequest.securityGroupIds, on: req.db)

        if let ttl = createRequest.ttlSeconds, ttl <= 0 {
            throw Abort(.badRequest, reason: "'ttlSeconds' must be positive")
        }

        let container = IAMNode(type: .project, id: projectId)
        let sandbox: Sandbox
        let labels: AuthorizedInitialLabels
        if let forkSource {
            sandbox = try forkSource.makeSandbox(
                name: createRequest.name, projectID: projectId, environment: environment,
                env: createRequest.env, ttlSeconds: createRequest.ttlSeconds)
            labels = try await req.authorizedCopyLabels(
                createRequest.labels, of: forkSource.snapshot, from: forkSource.snapshot.$project.id, in: container,
                creatingWith: "sandbox:create")
            sandbox.annotations = createRequest.annotations ?? forkSource.snapshot.annotations
        } else {
            let cpus = createRequest.cpus ?? 1
            let memory = createRequest.memory ?? Int64(1024 * 1024 * 1024)
            try validateMachineSize(cpus: cpus, memory: memory, sizedFromSnapshot: false)
            if let disk = createRequest.disk { try validateDiskSize(disk) }

            // CPU template (issue #428): admission-validated against the known
            // static templates; the agent's Firecracker still rejects templates
            // its host cannot honour. A fork inherits the snapshot's recorded
            // template — the checkpointed guest state is already baked with it.
            var cpuTemplate: String?
            if let requested = createRequest.cpuTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
                !requested.isEmpty
            {
                let normalized = requested.uppercased()
                guard SandboxCPUTemplate.known.contains(normalized) else {
                    throw Abort(
                        .badRequest,
                        reason:
                            "Unknown cpuTemplate '\(requested)'. Known templates: \(SandboxCPUTemplate.known.sorted().joined(separator: ", "))"
                    )
                }
                cpuTemplate = normalized
            }

            sandbox = Sandbox(
                name: createRequest.name,
                projectID: projectId,
                environment: environment,
                image: (createRequest.image ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                cpus: cpus,
                memory: memory,
                disk: createRequest.disk,
                entrypoint: createRequest.entrypoint,
                cmd: createRequest.cmd,
                env: createRequest.env ?? [:],
                workingDir: createRequest.workingDir,
                ttlSeconds: createRequest.ttlSeconds,
                cpuTemplate: cpuTemplate
            )
            labels = try await req.authorizedInitialLabels(
                createRequest.labels, in: container, creatingWith: "sandbox:create")
            sandbox.annotations = createRequest.annotations ?? [:]
        }
        sandbox.resourceClass = resourceClass

        let accepted = try await admit(
            [sandbox], labels: labels, project: project, environment: environment, network: network,
            restoreSnapshotID: forkSource?.snapshot.id, start: createRequest.start ?? false, req: req
        ).accepted[0]
        return try await SandboxController.acceptedResponse(for: sandbox, accepted, on: req)
    }

    // MARK: - Shared admission

    static let maxEnvironmentVariables = 256

    /// Root disk of a sandbox whose request names none, set when it is placed on
    /// a host that can apply it. The disk is sparse, so it costs its host only
    /// what the sandbox writes.
    static let defaultDiskBytes: Int64 = 10 * 1024 * 1024 * 1024

    /// Combined ceiling on the process configuration. 64 KiB is far
    /// past any real container's argv and environment and far under the
    /// 1 MiB request body, so the field bound — not the transport — is
    /// what decides.
    static let maxProcessConfigurationLength = 64 * 1024

    /// Bounds the process fields *together*, not just individually.
    ///
    /// Per-element and per-count ceilings alone leave the product
    /// unbounded: 256 arguments of 4096 characters is a megabyte, and so
    /// is the environment beside it. That matters more here than at any
    /// other create site, because unlike a name this payload is not
    /// written once and read on demand — it rides `DesiredStateMessage`
    /// to the agent on every reconcile, for the life of the sandbox.
    static func validateProcessConfigurationSize(
        entrypoint: [String]?, cmd: [String]?, env: [String: String]?
    ) throws {
        func length(of strings: [String]) -> Int {
            strings.reduce(into: 0) { $0 += Validate.length($1) }
        }
        var total = length(of: entrypoint ?? [])
        total += length(of: cmd ?? [])
        for (key, value) in env ?? [:] {
            total += Validate.length(key) + Validate.length(value)
        }
        guard total <= maxProcessConfigurationLength else {
            throw Abort(
                .badRequest,
                reason: "'entrypoint', 'cmd' and 'env' must total "
                    + "\(maxProcessConfigurationLength) characters or fewer")
        }
    }

    static func validateDiskSize(_ disk: Int64) throws {
        guard disk > 0 else {
            throw Abort(.badRequest, reason: "'disk' must be positive")
        }
        guard disk <= WorkloadSizeLimits.maxSandboxDiskBytes else {
            throw Abort(
                .badRequest,
                reason: "'disk' must not exceed \(WorkloadSizeLimits.maxSandboxDiskBytes) bytes")
        }
    }

    static func validateMachineSize(cpus: Int, memory: Int64, sizedFromSnapshot: Bool) throws {
        // Both figures are bounded above as well as below (issue #826). A
        // sandbox has no `maxCpu`/`maxMemory` ceiling to bound it transitively
        // the way a VM's create does, so these are the only gate between a
        // caller-supplied size and the quota arithmetic it is summed into — and
        // a sandbox's memory is additionally the estimate its snapshots reserve
        // storage against. A size no host could ever satisfy is a mistake the
        // API can catch, not a workload it should commit unplaceably.
        //
        // A restore or fork sizes itself from the source snapshot, so the
        // reason names that instead of a field the caller never sent.
        guard cpus > 0 else {
            throw Abort(.badRequest, reason: "'cpus' must be positive")
        }
        guard cpus <= WorkloadSizeLimits.maxVCPUs else {
            throw Abort(
                .badRequest,
                reason: sizedFromSnapshot
                    ? "The source sandbox's vCPU count must not exceed \(WorkloadSizeLimits.maxVCPUs)"
                    : "'cpus' must not exceed \(WorkloadSizeLimits.maxVCPUs)")
        }
        guard memory > 0 else {
            throw Abort(.badRequest, reason: "'memory' must be positive")
        }
        guard memory <= WorkloadSizeLimits.maxMemoryBytes else {
            throw Abort(
                .badRequest,
                reason: sizedFromSnapshot
                    ? "The source sandbox's memory must not exceed \(WorkloadSizeLimits.maxMemoryBytes) bytes"
                    : "'memory' must not exceed \(WorkloadSizeLimits.maxMemoryBytes) bytes")
        }
    }

    /// The NIC every sandbox of one request gets; both nil means none.
    struct ResolvedNetwork: Sendable {
        let id: UUID?
        let name: String?
        let securityGroupIDs: [UUID]
    }

    static func resolveNetwork(
        forkSource: ForkSource?, projectID: UUID, networkID: UUID?, networkName: String?,
        securityGroupIDs: [UUID]?, on db: any Database
    ) async throws -> ResolvedNetwork {
        // The network the fork inherits when it named none (STR-104). Only
        // within the source's own project: networks are project-scoped, so a
        // cross-project fork has to name one in the target — and saying that
        // is better than resolving the source's id against a project it does
        // not belong to and reporting it as "not found".
        let inheritedNetworkID: UUID? = try {
            guard let forkSource, let sourceNetworkID = forkSource.networkID,
                networkID == nil, networkName == nil
            else { return nil }
            guard forkSource.sandbox.$project.id == projectID else {
                throw Abort(
                    .badRequest,
                    reason:
                        "The snapshot's sandbox has a NIC and this fork lands in a different project, so it must name a network of its own: a checkpoint's network device cannot be dropped on restore"
                )
            }
            return sourceNetworkID
        }()

        // The NIC's security groups (STR-34), validated against this project
        // before anything is written. Naming groups without a network is a
        // mistake worth reporting rather than silently dropping: there would
        // be no NIC for them to land on.
        let requestedSecurityGroupIds = try await SecurityGroupService.resolveRequestedGroupIDs(
            securityGroupIDs, projectID: projectID, on: db)
        if !requestedSecurityGroupIds.isEmpty,
            networkID == nil, networkName == nil,
            inheritedNetworkID == nil
        {
            throw Abort(
                .badRequest,
                reason: "'securityGroupIds' needs a network: without one the sandbox has no interface to attach to")
        }
        // A fork that names no groups keeps the source's. The project's default
        // group lets all traffic out, so falling back to it would open up the
        // copies of a sandbox that was locked down. Groups are project-scoped,
        // so a fork in another project does get that project's default.
        let securityGroupIDs: [UUID]
        if requestedSecurityGroupIds.isEmpty, let forkSource, forkSource.sandbox.$project.id == projectID {
            securityGroupIDs = forkSource.securityGroupIDs
        } else {
            securityGroupIDs = requestedSecurityGroupIds
        }
        return ResolvedNetwork(
            id: networkID ?? inheritedNetworkID, name: networkName,
            securityGroupIDs: securityGroupIDs)
    }

    /// Commits `sandboxes` as one unit — all of them or none — and starts
    /// placing each one. Returns one accepted mutation per sandbox, in order.
    ///
    /// `responseBody` builds the response inside the transaction, for a request
    /// that creates more than one sandbox. An idempotency claim names one
    /// resource, so a replay can rebuild a single sandbox's response from its
    /// row but has to be handed the whole of a batch's.
    static func admit(
        _ sandboxes: [Sandbox], labels: AuthorizedInitialLabels, project: Project, environment: String,
        network: ResolvedNetwork,
        restoreSnapshotID: UUID?, start: Bool = false, req: Request,
        responseBody: (@Sendable ([ResourceMutation.Accepted], any Database) async throws -> Data)? = nil
    ) async throws -> (accepted: [ResourceMutation.Accepted], responseBody: Data?) {
        let actor = try req.requireMutationActor()
        let projectId = try project.requireID()
        let initialDesiredStatus: DesiredSandboxStatus =
            restoreSnapshotID == nil && !start ? .stopped : .running

        // Quota admission check, the sandbox insert, its NIC + address rows, the
        // initial desired-state bump, and the create's attribution event commit
        // (or roll back) as one transaction, mirroring VM creation. Sandboxes
        // draw from the same vCPU/memory pools as VMs, count against the sandbox
        // count limit, and reserve no storage (issue #415).
        //
        // IPAM serializes concurrent allocations with a per-network advisory
        // lock (a VM-vs-sandbox race lands in different tables, which no
        // unique index can span); each table's unique (network, address)
        // index still backstops same-table races (issue #416). A violation
        // poisons the whole Postgres transaction, so the retry wraps the
        // transaction: the loser re-reads the used set and allocates the
        // next free address.
        let accepted: [ResourceMutation.Accepted]
        let body: Data?
        do {
            let initialGenerations = sandboxes.map(\.generation)
            (accepted, body) = try await DatabaseTransactionRetry.retrying(
                on: req.db, uniqueConstraints: DatabaseTransactionRetry.workloadCreateConstraints
            ) {
                // A retried attempt reuses these models after their inserts were
                // rolled back: reset the id/exists/generation so every attempt
                // starts as a fresh insert (see the VM create path).
                for (sandbox, generation) in zip(sandboxes, initialGenerations) {
                    DatabaseTransactionRetry.resetNewResource(sandbox, generation: generation)
                }
                return try await req.db.transaction { db -> ([ResourceMutation.Accepted], Data?) in
                    try await IdempotencyService.reserve(
                        req.idempotencyContext, actor: actor, on: db)
                    if let restoreSnapshotID {
                        try await SandboxController.requireSnapshotAvailableForFork(
                            restoreSnapshotID, on: db)
                    }
                    var accepted: [ResourceMutation.Accepted] = []
                    for sandbox in sandboxes {
                        do {
                            accepted.append(
                                try await insert(
                                    sandbox, labels: labels, project: project, environment: environment,
                                    network: network,
                                    desiredStatus: initialDesiredStatus, actor: actor, req: req, on: db))
                        } catch let error as Abort where sandboxes.count > 1 {
                            // A quota names what one sandbox needed, which reads
                            // as if the others had been created.
                            throw Abort(
                                error.status, headers: error.headers,
                                reason: "None of the \(sandboxes.count) sandboxes were created. "
                                    + "'\(sandbox.name)' was refused: \(error.reason)")
                        }
                    }
                    let body = try await responseBody?(accepted, db)
                    try await IdempotencyService.complete(
                        req.idempotencyContext,
                        actor: actor,
                        resourceKind: .sandbox,
                        resourceID: sandboxes[0].requireID(),
                        accepted: accepted[0],
                        responseBody: body,
                        on: db)
                    return (accepted, body)
                }
            }
        } catch let error as IPAMService.IPAMError {
            // The default network's subnet is full; the whole transaction rolled
            // back, so no sandbox was created.
            throw Abort(.conflict, reason: error.errorDescription ?? "No free IP addresses in the network")
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // Every attempt lost the same constraint — since STR-166 that
            // includes a squatted `spiffe://<td>/sandbox/<uuid>` beside the
            // address races. The transaction rolled back whole, so this is a
            // conflict rather than a server fault, worded as broadly as the VM
            // create path's for the same reason: the log names the constraint.
            req.logger.warning(
                "Sandbox create exhausted its retries on a constraint failure",
                metadata: [
                    "strato.project.id": .string(projectId.uuidString),
                    "error": .string(String(describing: error)),
                ])
            throw Abort(
                .conflict,
                reason: """
                    Could not create the sandbox: a uniqueness constraint could not be satisfied \
                    after retrying. Retry; if it persists, the server log names the constraint.
                    """)
        }

        // Place each sandbox in the background: the scheduler selects a
        // Firecracker-capable agent and persists hypervisorId, and the
        // desired-state sync carries the sandbox to its agent. Observed-state
        // reports — not this request — decide whether it converged.
        for (sandbox, accepted) in zip(sandboxes, accepted) {
            let sandboxID = try sandbox.requireID()
            req.resourceMutation.dispatch(
                .create, resourceType: Sandbox.self, resourceID: sandboxID,
                targetGeneration: accepted.targetGeneration, agentIDs: [],
                strategy: .placement { @Sendable [app = req.application] db in
                    try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: db)
                }, app: req.application)

            req.logger.info(
                "Sandbox creation accepted",
                metadata: [
                    LogMetadata.Key.sandboxID: .string(sandboxID.uuidString),
                    "mutation_id": .string(accepted.mutationID.uuidString),
                    "image": .string(sandbox.image),
                ])
        }
        return (accepted, body)
    }

    /// Everything one new sandbox writes, inside the caller's transaction.
    private static func insert(
        _ sandbox: Sandbox, labels: AuthorizedInitialLabels, project: Project, environment: String,
        network: ResolvedNetwork,
        desiredStatus: DesiredSandboxStatus, actor: MutationActor, req: Request, on db: any Database
    ) async throws -> ResourceMutation.Accepted {
        let projectID = try project.requireID()
        try await QuotaEnforcementService.reserveSandbox(
            for: project,
            environment: environment,
            vcpus: sandbox.cpus,
            memory: sandbox.memory,
            on: db
        )

        try await sandbox.save(labelsBy: actor, authorized: labels, on: db)
        let sandboxID = try sandbox.requireID()

        // A create stays stopped unless it asked to start. A fork resumes the captured
        // guest during create and must be desired-running so the
        // reconciler does not immediately pause it again.
        // The bump to generation 1 distinguishes "never confirmed by
        // any agent" (observed_generation 0) from "confirmed".
        sandbox.setDesiredStatus(desiredStatus)
        guard
            case .applied = try await sandbox.advanceDesiredStateGeneration(
                expectedGeneration: 0, on: db)
        else {
            throw Abort(
                .internalServerError,
                reason: "Failed to initialize the sandbox desired-state generation")
        }
        // One NIC on the requested logical network, IPAM-allocated by
        // the control plane (issue #416); no NIC when the caller
        // named no network (issue #765).
        try await SandboxController.attachNIC(
            to: sandboxID,
            projectID: projectID,
            requestedNetworkID: network.id,
            requestedNetworkName: network.name,
            securityGroupIDs: network.securityGroupIDs,
            on: db
        )

        // The NIC allocator can wait on its network lock. Start
        // the convergence budget and TTL only after admission has
        // finished, while keeping both stamps in this transaction.
        let acceptedAt = try await ClusterClock.read(on: db)
        sandbox.extendConvergenceDeadline(
            by: OperationResourceKind.sandbox.completionBudgetSeconds(for: .create),
            from: acceptedAt)
        // Fluent stamps `created_at` from the process clock on
        // insert. Rewrite it so the sandbox TTL uses the same
        // current PostgreSQL instant as its convergence budget.
        sandbox.createdAt = acceptedAt.date
        try await sandbox.update(on: db)

        // The create's attribution record and the client's handle on
        // the agent work that follows (ADR 0001 stage 4), for the
        // reason the VM create path appends its own: the retrying
        // transaction owns this insert, not
        // `ResourceMutation.accept`. Scope passed, not resolved,
        // for the same reason it is there.
        let rootOrganizationID = try await project.getRootOrganizationId(on: db)
        let event = try await ResourceEvent.record(
            .create, resourceKind: .sandbox, resourceID: sandboxID,
            actor: actor,
            scope: ResourceEvent.Scope(
                organizationID: rootOrganizationID,
                projectID: projectID,
                resourceName: sandbox.name,
                generation: sandbox.generation),
            on: db)

        // The sandbox's instance identity (STR-166): one registry
        // row naming `spiffe://<trust-domain>/sandbox/<id>`, in
        // this transaction and cascade-deleted with the row —
        // unconditional for the reason VMs are (see
        // `GuestIdentity.register(sandboxID:…)`).
        //
        // A fork lands here too, under the id just drawn for it,
        // so it is a new principal with a registration of its own
        // and none of its source's grants (STR-173). Nothing
        // copies or re-points the source's row: inheriting an
        // identity is precisely what a fork must not do.
        try await GuestIdentity.register(
            sandboxID: sandboxID,
            organizationID: rootOrganizationID,
            createdBy: req.actingUserID,
            configuration: req.controlPlaneConfiguration,
            on: db
        )

        return ResourceMutation.Accepted(
            mutationID: try event.requireID(), targetGeneration: sandbox.generation)
    }
}
