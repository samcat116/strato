import Fluent
import Foundation
import StratoShared
import Vapor

/// Forking a snapshot, one sandbox at a time through `POST /api/sandboxes` or
/// as a batch through `POST /api/sandboxes/:id/snapshots/:snapshotId/fork`
/// (STR-321). Both admit through `SandboxCreationWorkflow.admit`.
extension SandboxCreationWorkflow {

    // MARK: - Source

    /// A snapshot that has passed fork admission, with what a fork inherits.
    struct ForkSource {
        let snapshot: SandboxSnapshot
        let sandbox: Sandbox
        /// The logical network the checkpointed sandbox's NIC sits on, when it
        /// had one. A fork inherits it (see the shape gate below).
        let networkID: UUID?
        /// The groups that filter that NIC now. A fork inherits them with the
        /// network, so it never has more access than its source by omission.
        let securityGroupIDs: [UUID]

        /// A fork of this source. Only the environment may differ from the
        /// checkpoint: `env` is laid over the source's variables, and one that
        /// isn't named keeps the source's value.
        ///
        /// The processes in the checkpoint already have their environment and
        /// nothing can change it from outside, so these variables reach the
        /// commands run in the fork (`Sandbox.execEnvironment(overlaying:)`),
        /// not the workload that was already running.
        func makeSandbox(
            name: String, projectID: UUID, environment: String, env: [String: String]?, ttlSeconds: Int?
        ) throws -> Sandbox {
            try validateMachineSize(cpus: sandbox.cpus, memory: sandbox.memory, sizedFromSnapshot: true)
            var merged = sandbox.env
            if let env {
                try Validate.guestEnvironment(env)
                merged.merge(env) { _, fork in fork }
                try Validate.stringMap(merged, "env", maxEntries: maxEnvironmentVariables)
                try validateProcessConfigurationSize(
                    entrypoint: sandbox.entrypoint, cmd: sandbox.cmd, env: merged)
            }
            let fork = Sandbox(
                name: name,
                projectID: projectID,
                environment: environment,
                image: sandbox.image,
                cpus: sandbox.cpus,
                memory: sandbox.memory,
                disk: sandbox.disk,
                entrypoint: sandbox.entrypoint,
                cmd: sandbox.cmd,
                env: merged,
                workingDir: sandbox.workingDir,
                ttlSeconds: ttlSeconds,
                restoredFromSnapshotId: snapshot.id,
                cpuTemplate: snapshot.cpuTemplate
            )
            fork.imageDigest = sandbox.imageDigest
            return fork
        }
    }

    /// Loads a snapshot the caller may fork and refuses one that could never be
    /// forked. `requireSnapshotAvailableForFork` repeats the parts that can
    /// change under the lineage lock.
    ///
    /// Takes `sandbox:export`, the action for taking the checkpoint elsewhere,
    /// not `sandbox:read`: whoever owns the fork can run commands in it, so a
    /// fork gives away the source's memory and files like a download does.
    static func resolveForkSource(
        snapshotID: UUID, namesNetwork: Bool, req: Request
    ) async throws -> ForkSource {
        let canForkSnapshot = try await req.can(
            "sandbox:export", on: IAMNode(type: .sandboxSnapshot, id: snapshotID))
        guard canForkSnapshot else {
            throw Abort(
                .forbidden,
                reason: "You don't have permission to fork this snapshot. It takes sandbox:export, because "
                    + "a fork holds everything the source had in memory and on disk")
        }
        guard let snapshot = try await SandboxSnapshot.find(snapshotID, on: req.db) else {
            throw Abort(.notFound, reason: "Restore snapshot not found")
        }
        guard snapshot.isReady else {
            throw Abort(
                .conflict,
                reason: "Snapshot cannot be forked in status '\(snapshot.status.rawValue)'")
        }
        guard let source = try await Sandbox.find(snapshot.$sandbox.id, on: req.db) else {
            throw Abort(.conflict, reason: "Snapshot source sandbox no longer exists")
        }
        // The fork must have at least one place to land: the snapshot's
        // own agent (local artifacts) or, once exported, any compatible
        // agent (issue #428). The scheduler applies the per-agent
        // compatibility filters at placement; this gate only rejects
        // forks that could never place anywhere.
        let pinnedAgent: Agent?
        if let pinnedAgentID = snapshot.agentId, let pinnedAgentUUID = UUID(uuidString: pinnedAgentID) {
            pinnedAgent = try await Agent.find(pinnedAgentUUID, on: req.db)
        } else {
            pinnedAgent = nil
        }
        guard pinnedAgent != nil || snapshot.isExported else {
            throw Abort(
                .conflict,
                reason:
                    "Snapshot has no available owning agent and no exported copy; export snapshots before their agent goes away to keep them forkable"
            )
        }
        guard SandboxSnapshotForkLayout.supportsFork(snapshot.forkLayoutVersion) else {
            throw Abort(
                .conflict,
                reason: "Snapshot was not captured in a fork-compatible jailed layout")
        }
        guard
            snapshot.guestControlProtocolVersion.map(SandboxGuestControlProtocol.supports) == true
        else {
            throw Abort(
                .conflict,
                reason:
                    "Snapshot uses unsupported guest control protocol "
                    + "\(snapshot.guestControlProtocolVersion.map(String.init) ?? "missing"); "
                    + "version \(SandboxGuestControlProtocol.currentVersion) is required. "
                    + "Delete this snapshot and recapture it after upgrading the sandbox guest image."
            )
        }
        // The fork's NIC shape has to match the checkpoint's (STR-104). A
        // snapshot load can repoint a network device at a different host
        // TAP but can neither add nor drop one, so a fork that disagrees
        // with its source about having a NIC is unbootable — and the
        // agent, which can prove the checkpoint's device set from the
        // archived config drive, refuses it permanently.
        //
        // Which makes the NIC part of the shape a fork *inherits*, exactly
        // like its image and vCPU/memory: naming no network gets the
        // source's, rather than dropping a device the restore cannot drop.
        // The fork still gets its own MAC and IPAM allocation — sharing
        // those with a possibly-live source is the thing `reidentify`
        // exists to prevent. Naming one explicitly still works and is the
        // only option when the fork lands in a different project, since
        // networks are project-scoped.
        let networkInterface = try await source.$networkInterfaces.query(on: req.db)
            .with(\.$securityGroupMemberships).first()
        let networkID = networkInterface?.logicalNetworkID
        if networkID == nil, namesNetwork {
            throw Abort(
                .conflict,
                reason:
                    "The snapshot's sandbox has no NIC, so the fork cannot have a network: a checkpoint's device set cannot grow one on restore"
            )
        }
        // …and a *host* that can point the checkpointed network device at
        // the fork's TAP. Capture needs no such thing, so a networked
        // snapshot can exist on a host that cannot fork it; without this
        // the only place that shows up is a permanent agent-side refusal
        // the caller sees as a degraded sandbox. Same shape as the gate
        // above it: only refuse a fork that could never place anywhere,
        // and leave the per-agent filtering to the scheduler.
        if networkID != nil, !snapshot.isExported, let pinnedAgent,
            let blocker = SandboxSnapshotCompatibility.networkedForkBlocker(target: pinnedAgent)
        {
            throw Abort(.conflict, reason: blocker)
        }
        return ForkSource(
            snapshot: snapshot, sandbox: source, networkID: networkID,
            securityGroupIDs: networkInterface?.securityGroupMemberships.map(\.$securityGroup.id) ?? [])
    }

    // MARK: - Batch

    /// The most forks one request may create. All of them are admitted in one
    /// transaction that holds the project's quota locks.
    static let maxForksPerRequest = 32

    /// Forks one snapshot into several sandboxes, all or none (STR-321).
    static func forkBatch(from snapshot: SandboxSnapshot, req: Request) async throws -> Response {
        let request = try req.content.decodeValidated(ForkSandboxSnapshotRequest.self)
        let source = try await resolveForkSource(
            snapshotID: snapshot.requireID(),
            namesNetwork: request.networkId != nil || request.networkName != nil,
            req: req)

        // The route already names the source, so its project and environment are
        // the defaults. `resolveProjectForCreate` still checks `sandbox:create`.
        let sourceProjectID = source.sandbox.$project.id
        let staysInProject = request.projectId == nil || request.projectId == sourceProjectID
        let (project, environment) = try await req.resolveProjectForCreate(
            requestedProjectId: request.projectId ?? sourceProjectID,
            requestedEnvironment: request.environment ?? (staysInProject ? source.sandbox.environment : nil),
            action: "sandbox:create",
            resourceKind: "sandboxes")
        let projectID = try project.requireID()
        let resourceClass = try await WorkloadResourceClassService.resolve(
            request.resourceClass, project: project, req: req)
        let network = try await resolveNetwork(
            forkSource: source, projectID: projectID,
            networkID: request.networkId, networkName: request.networkName,
            securityGroupIDs: request.securityGroupIds, on: req.db)

        let labels = try await req.authorizedCopyLabels(
            request.labels, of: source.snapshot, from: source.snapshot.$project.id,
            in: IAMNode(type: .project, id: projectID), creatingWith: "sandbox:create")
        let forks = request.requestedForks
        let sandboxes = try zip(forks, request.names(sourceName: source.sandbox.name)).map { fork, name in
            let sandbox = try source.makeSandbox(
                name: name, projectID: projectID, environment: environment,
                env: request.environmentVariables(for: fork), ttlSeconds: request.ttlSeconds)
            sandbox.resourceClass = resourceClass
            sandbox.startAsCopy(of: source.snapshot, labels: labels, annotations: request.annotations)
            return sandbox
        }

        let admitted = try await admit(
            sandboxes, project: project, environment: environment, network: network,
            restoreSnapshotID: snapshot.requireID(), req: req,
            responseBody: { accepted, db in
                var forks: [AcceptedMutation<SandboxDetailResponse>] = []
                for (sandbox, accepted) in zip(sandboxes, accepted) {
                    forks.append(
                        AcceptedMutation(
                            try await SandboxController.detailResponse(for: sandbox, on: req, database: db),
                            accepted))
                }
                let response = Response()
                try response.content.encode(ForkSandboxSnapshotResponse(forks: forks))
                return response.body.data ?? Data()
            })
        return forkBatchResponse(body: admitted.responseBody ?? Data())
    }

    /// Answers a repeated batch with its forks as they are now, once the
    /// caller is shown to still have access to them. A fork that has been
    /// deleted since keeps the entry the first answer stored.
    static func replayForkBatch(body: Data, req: Request) async throws -> Response {
        // Redact every cached fork before decoding, including legacy payloads.
        // Only current, authorized rows can recover their values below.
        let redacted = try SandboxCachedMutationResponse.redactingEnvironment(in: body, batch: true)
        let stored = try ContentConfiguration.global.requireDecoder(for: .json).decode(
            ForkSandboxSnapshotResponse.self, from: ByteBuffer(data: redacted), headers: [:])
        let remaining = try await Sandbox.query(on: req.db)
            .filter(\.$id ~~ stored.forks.compactMap(\.resource.id)).all()
        let current = Dictionary(uniqueKeysWithValues: try remaining.map { (try $0.requireID(), $0) })
        var forks: [AcceptedMutation<SandboxDetailResponse>] = []
        for fork in stored.forks {
            guard let id = fork.resource.id, let sandbox = current[id] else {
                forks.append(fork)
                continue
            }
            try await req.authorize("sandbox:read", on: IAMNode(type: .sandbox, id: id))
            forks.append(
                AcceptedMutation(
                    try await SandboxController.detailResponse(for: sandbox, on: req),
                    .init(mutationID: fork.mutationId, targetGeneration: fork.targetGeneration)))
        }
        let response = Response(status: .accepted)
        try response.content.encode(ForkSandboxSnapshotResponse(forks: forks))
        return response
    }

    private static func forkBatchResponse(body: Data) -> Response {
        Response(
            status: .accepted, headers: ["Content-Type": "application/json; charset=utf-8"],
            body: .init(data: body))
    }
}

/// `POST /api/sandboxes/:id/snapshots/:snapshotId/fork`. Everything here is
/// shared by the whole batch except what an entry of `forks` sets.
struct ForkSandboxSnapshotRequest: Content, ValidatedRequestBody {
    struct Fork: Content {
        let name: String?
        let env: [String: String]?
    }

    /// How many forks to make when none needs settings of its own. Mutually
    /// exclusive with `forks`.
    let count: Int?
    var forks: [Fork]?
    /// The base of generated names: `name-1`, `name-2`, and so on.
    var name: String?
    /// Variables for every fork. An entry's own `env` wins over these.
    let env: [String: String]?
    let ttlSeconds: Int?
    let projectId: UUID?
    let environment: String?
    let resourceClass: WorkloadResourceClassReference?
    let networkId: UUID?
    let networkName: String?
    let securityGroupIds: [UUID]?
    /// For every fork. Omitted takes the snapshot's.
    let labels: [String: String]?
    let annotations: [String: String]?

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        guard (count == nil) != (forks == nil) else {
            throw Abort(.badRequest, reason: "Exactly one of 'count' or 'forks' must be provided")
        }
        let size = count ?? forks?.count ?? 0
        guard (1...SandboxCreationWorkflow.maxForksPerRequest).contains(size) else {
            throw Abort(
                .badRequest,
                reason: "A request must create between 1 and \(SandboxCreationWorkflow.maxForksPerRequest) forks")
        }
        name = try Validate.name(name)
        try Validate.stringMap(env, "env", maxEntries: SandboxCreationWorkflow.maxEnvironmentVariables)
        forks = try forks?.enumerated().map { index, fork in
            try Validate.stringMap(
                fork.env, "forks[\(index)].env", maxEntries: SandboxCreationWorkflow.maxEnvironmentVariables)
            return Fork(name: try Validate.name(fork.name, "forks[\(index)].name"), env: fork.env)
        }
        try Validate.list(securityGroupIds, "securityGroupIds", max: SecurityGroup.maxGroupsPerNIC)
        if let ttlSeconds, ttlSeconds <= 0 {
            throw Abort(.badRequest, reason: "'ttlSeconds' must be positive")
        }
    }

    var requestedForks: [Fork] {
        forks ?? Array(repeating: Fork(name: nil, env: nil), count: count ?? 0)
    }

    /// One name per fork: its own, or the base name with its place in the
    /// batch. The base is shortened when the ending would not fit otherwise.
    func names(sourceName: String) throws -> [String] {
        let forks = requestedForks
        return try forks.enumerated().map { index, fork in
            if let name = fork.name { return name }
            // One fork has nothing to be told apart from.
            let number = forks.count == 1 ? "" : "-\(index + 1)"
            let ending = name == nil ? "-fork\(number)" : number
            let base = (name ?? sourceName).unicodeScalars.prefix(Validate.nameLength - Validate.length(ending))
            return try Validate.name("\(String(base))\(ending)")
        }
    }

    func environmentVariables(for fork: Fork) -> [String: String]? {
        guard let env else { return fork.env }
        return env.merging(fork.env ?? [:]) { _, own in own }
    }
}

/// The forks in the order the request listed them.
struct ForkSandboxSnapshotResponse: Content {
    let forks: [AcceptedMutation<SandboxDetailResponse>]
}
