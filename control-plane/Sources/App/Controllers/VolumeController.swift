import Fluent
import NIOConcurrencyHelpers
import SQLKit
import Vapor
import StratoShared

struct VolumeController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let volumes = routes.grouped("api", "volumes")
        let volumeSnapshots = routes.grouped("api", "volume-snapshots")

        // Volume CRUD operations
        volumes.get(use: listVolumes)
        volumes.post(use: createVolume).supportsIdempotency()
        volumes.get(":volumeId", use: getVolume)
        volumes.put(":volumeId", use: updateVolume)
        volumes.delete(":volumeId", use: deleteVolume).supportsIdempotency()

        // Volume actions
        volumes.post(":volumeId", "attach", use: attachVolume).supportsIdempotency()
        volumes.post(":volumeId", "detach", use: detachVolume).supportsIdempotency()
        volumes.post(":volumeId", "resize", use: resizeVolume).supportsIdempotency()
        volumes.post(":volumeId", "io-limits", use: setIOLimits).supportsIdempotency()
        volumes.post(":volumeId", "snapshot", use: createSnapshot).supportsIdempotency()
        volumes.post(":volumeId", "clone", use: cloneVolume).supportsIdempotency()

        // Snapshot operations
        volumes.get(":volumeId", "snapshots", use: listSnapshots)
        volumes.put(":volumeId", "snapshots", ":snapshotId", use: updateSnapshot)
        volumes.delete(":volumeId", "snapshots", ":snapshotId", use: deleteSnapshot).supportsIdempotency()
        volumes.post(":volumeId", "snapshots", ":snapshotId", "restore", use: restoreSnapshot)
            .supportsIdempotency()
        volumes.post(":volumeId", "snapshots", ":snapshotId", "export", use: exportSnapshot)
            .supportsIdempotency()
        volumeSnapshots.get(use: listProjectSnapshots)
    }

    // MARK: - List Volumes

    /// List all volumes the user has access to
    /// GET /api/volumes
    /// Query params: project_id (optional), status (optional),
    /// limit/offset (optional) — select the page.
    @Sendable
    func listVolumes(req: Request) async throws -> PagedResponse<VolumeResponse> {
        let paging = try ListPaging.decode(from: req)
        // Build query
        var query = try Volume.query(on: req.db).filter(req.metadataFilters())

        // Filter by project if specified
        var visibility: ProjectVisibility?
        if let projectId = try req.uuidQuery("project_id") {
            // Verify user has access to the project
            try await req.authorize(
                "project:read", on: IAMNode(type: .project, id: projectId), "You don't have access to this project")

            query = query.filter(\.$project.$id == projectId)
        } else {
            // Narrow to the projects the caller could reach, then let the
            // evaluator decide the ones that carry rows (`ProjectVisibility`).
            let resolved = try await ProjectVisibility.resolve(on: req)
            guard try await !resolved.listsNoRows(on: req) else {
                return PagedResponse(items: [], total: 0, limit: paging.limit, offset: paging.offset)
            }
            if let candidates = resolved.candidateProjectIDs {
                query = query.filter(\.$project.$id ~~ candidates)
            }
            visibility = resolved
        }

        // Filter by status if specified
        if let status = try req.enumQuery("status", as: VolumeStatus.self) {
            query = query.filter(\.$status == status)
        }

        // Filter by volume type if specified
        if let volumeType = try req.enumQuery("type", as: VolumeType.self) {
            query = query.filter(\.$volumeType == volumeType)
        }

        // Project decisions depend only on project IDs, not volume details.
        // Select the readable projects first, then let PostgreSQL count and
        // slice volumes before replica hydration and response construction.
        if let visibility {
            let projectIDs = try await query.copy().unique().all(\.$project.$id)
            let readable = try await visibility.readableProjects(among: projectIDs, on: req)
            guard !readable.isEmpty else {
                return PagedResponse(items: [], total: 0, limit: paging.limit, offset: paging.offset)
            }
            query = query.filter(\.$project.$id ~~ Array(readable))
        }
        let total = try await query.copy().count()
        guard paging.offset < total else {
            return PagedResponse(items: [], total: total, limit: paging.limit, offset: paging.offset)
        }
        let volumes =
            try await query
            .sort(\.$createdAt, .descending).sort(\.$id, .descending)
            .range(paging.offset..<(paging.offset + min(paging.limit, total - paging.offset)))
            .all()
        let items = try await VolumeService.responses(for: volumes, on: req.db)
        return PagedResponse(items: items, total: total, limit: paging.limit, offset: paging.offset)
    }

    // MARK: - Create Volume

    /// Create a new volume
    /// POST /api/volumes
    @Sendable
    func createVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let request = try req.content.decodeValidated(CreateVolumeRequest.self)

        let project = try await req.authorizedProjectForCreate(
            requested: request.projectId,
            action: "volume:create", resourceKind: "volumes")
        let projectId = try project.requireID()
        // Which of the project's environments the bytes are charged to
        // (STR-181). Volumes have never carried one, which is the structural
        // reason nothing counted them: a quota's scope predicate filters on it.
        let environment = try project.resolveEnvironment(request.environment)

        // Validate volume type. Format is pool-dependent and is resolved once
        // the selected backend is known below.
        let volumeType = try VolumeNaming.parseVolumeType(request.volumeType)
        guard volumeType == .data else {
            throw Abort(
                .badRequest,
                reason: "Boot volumes are created and owned by the VM lifecycle; create a data volume instead")
        }

        // Resolve the source image (if any) up front, so a bad image ID fails
        // the request instead of surfacing later as a failed volume.
        var sourceImage: Image?
        if let sourceImageId = request.sourceImageId {
            guard let image = try await Image.find(sourceImageId, on: req.db) else {
                throw Abort(.notFound, reason: "Source image not found")
            }

            // The caller must be able to read the image before using it as a
            // volume source: provisioning hands the agent a signed download URL
            // for it, so accepting an unauthorized image ID would let a user
            // materialize another project's image into their own volume.
            try await req.authorize(
                "image:read", on: IAMNode(type: .image, id: sourceImageId), "Access denied to image")

            guard image.status == .ready else {
                throw Abort(.badRequest, reason: "Source image is not ready (status: '\(image.status.rawValue)')")
            }
            try await image.$artifacts.load(on: req.db)
            guard image.usableDiskArtifact != nil else {
                throw Abort(
                    .badRequest,
                    reason: "Source image does not have a usable disk-image artifact")
            }
            sourceImage = image
        }

        var sourceSnapshot: VolumeSnapshot?
        if let sourceSnapshotID = request.sourceSnapshotId {
            guard request.sourceImageId == nil else {
                throw Abort(.badRequest, reason: "A volume is created from an image or from a snapshot, not both")
            }
            sourceSnapshot = try await exportedSnapshot(sourceSnapshotID, in: projectId, req: req)
        }

        // Validate the requested size before converting, mirroring the VM and
        // sandbox create paths: a non-positive or oversized value must return
        // 400, never reach the (now non-trapping) GiB→bytes conversion as an
        // out-of-range operand.
        guard request.sizeGB > 0 else {
            throw Abort(.badRequest, reason: "'sizeGB' must be positive")
        }
        guard request.sizeGB <= Volume.maxSizeGB else {
            throw Abort(
                .badRequest,
                reason: "'sizeGB' exceeds the maximum volume size of \(Volume.maxSizeGB) GiB")
        }
        guard let sizeBytes = request.sizeGB.gbToBytes else {
            throw Abort(.badRequest, reason: "'sizeGB' is too large")
        }

        // Source-backed volumes inherit the image's native virtual size before
        // any requested growth is applied. Stored object bytes are not a bound
        // for sparse images, so placement and quota both use the virtual size
        // measured from the artifact at ingestion. Legacy or unsupported image
        // formats without that measurement fail closed instead of pinning a
        // volume to a host that can never admit it.
        let sourceSizeBound: Int64
        if let sourceImage, let artifact = sourceImage.usableDiskArtifact {
            guard let virtualSize = artifact.virtualSize else {
                throw Abort(
                    .badRequest,
                    reason:
                        "Source image disk size is unknown. Re-upload the disk artifact so Strato can measure its virtual size."
                )
            }
            sourceSizeBound = max(sourceImage.defaultDisk ?? 0, virtualSize)
        } else {
            sourceSizeBound = sourceSnapshot?.size ?? 0
        }
        let admittedSizeBytes = max(sizeBytes, sourceSizeBound)
        guard admittedSizeBytes <= WorkloadSizeLimits.maxDiskBytes else {
            throw Abort(
                .badRequest,
                reason: "The source exceeds the maximum supported volume size")
        }

        try Self.validateIOLimits(iopsTotal: request.iopsTotal, bpsTotal: request.bpsTotal)

        // Omission preserves the historical default-local behavior exactly.
        // An explicit Ceph pool must belong to this project through its scoped
        // access row; a pool id is never an authority shortcut.
        let pool = try await StoragePool.resolveForCreate(
            requestedPoolID: request.poolId, projectID: projectId, on: req.db)
        let format: VolumeFormat
        if pool.mode == .ceph {
            format = try request.format.map(VolumeNaming.parseFormat) ?? .raw
            guard format == .raw else {
                throw Abort(.badRequest, reason: "Ceph RBD volumes require format 'raw'")
            }
            // Quota charges provisioned bytes; it says nothing about whether
            // the shared cluster has room (STR-163).
            try await CephCapacityAdmission.requireHeadroom(
                in: pool, for: "a new volume", on: req.db, logger: req.logger)
        } else {
            format = try VolumeNaming.parseFormat(request.format)
        }

        let requestsIOLimits = request.iopsTotal != nil || request.bpsTotal != nil
        if sourceSnapshot != nil {
            // An older agent would not know what to make the volume from.
            let agents = try await Self.eligibleAgents(
                for: projectId, fromExport: true, on: req.db, app: req.application)
            let instant = try await ClusterClock.read(on: req.db)
            let capable =
                switch pool.mode {
                case .local:
                    VolumeService.selectVolumeAgent(
                        from: agents, memberAgentIds: pool.memberAgentIds,
                        requiresIOLimits: requestsIOLimits, at: instant)
                case .ceph:
                    VolumeService.selectCephReconciler(
                        from: agents, pool: pool, requiresIOLimits: requestsIOLimits, at: instant)
                }
            guard capable != nil else {
                throw Abort(
                    .conflict,
                    reason: "No online agent of this storage pool can create volumes from exported snapshots yet")
            }
        } else if requestsIOLimits {
            let agents = try await Self.eligibleAgents(
                for: projectId, fromExport: false, on: req.db, app: req.application)
            let instant = try await ClusterClock.read(on: req.db)
            let capable: Agent?
            switch pool.mode {
            case .local:
                capable = VolumeService.selectVolumeAgent(
                    from: agents, memberAgentIds: pool.memberAgentIds,
                    requiresIOLimits: true, at: instant)
            case .ceph:
                capable = VolumeService.selectCephReconciler(
                    from: agents, pool: pool, requiresIOLimits: true, at: instant)
            }
            guard capable != nil else {
                throw Abort(
                    .conflict,
                    reason:
                        "No eligible QEMU agent explicitly supports per-volume I/O limits for this storage pool."
                )
            }
        }

        let container = IAMNode(type: .project, id: projectId)
        let labels: AuthorizedInitialLabels
        if let sourceSnapshot {
            labels = try await req.authorizedCopyLabels(
                request.labels, of: sourceSnapshot, from: sourceSnapshot.$project.id, in: container,
                creatingWith: "volume:create")
        } else {
            labels = try await req.authorizedInitialLabels(request.labels, in: container, creatingWith: "volume:create")
        }

        // Create volume record
        let volumeId = UUID()
        let volume = Volume(
            id: volumeId,
            name: request.name,
            description: request.description ?? "",
            projectID: projectId,
            environment: environment,
            size: admittedSizeBytes,
            format: format,
            volumeType: volumeType,
            status: .creating,
            createdByID: req.actingUserID,
            poolID: pool.id,
            sourceImageID: request.sourceImageId,
            blockMode: request.blockMode ?? .conservative
        )
        // Set before the insert rather than through a follow-up mutation, so a
        // volume never exists uncapped even briefly (STR-19).
        volume.iopsTotal = request.iopsTotal
        volume.bpsTotal = request.bpsTotal
        volume.createArtifactID = sourceImage?.usableDiskArtifact?.id
        volume.sourceSnapshotID = sourceSnapshot?.id
        volume.annotations = request.annotations ?? sourceSnapshot?.annotations ?? [:]

        let app = req.application
        // Bind to a `let` so the `@Sendable` dispatch closure captures an
        // immutable copy rather than the mutable `sourceImage` var.
        let poolID = try pool.requireID()
        let sourceImageID = request.sourceImageId
        let sourceSnapshotID = request.sourceSnapshotId
        let isFromExport = sourceSnapshotID != nil
        let localPlacementAgents =
            pool.mode == .local
            ? try await Self.eligibleAgents(for: projectId, fromExport: isFromExport, on: req.db, app: app) : []

        volume.setDesiredStatus(.present)
        volume.generation = 1

        // The first visible desired state is generation 1. Reserve storage
        // first, then commit the insert and attribution
        // together. Create cannot use `ResourceMutation.accept`, because that
        // service operates on a row that already exists.
        let accepted: ResourceMutation.Accepted
        let reservationAgentID = NIOLockedValueBox<String?>(nil)
        do {
            accepted = try await req.db.transaction { db -> ResourceMutation.Accepted in
                try await IdempotencyService.reserve(
                    req.idempotencyContext, actor: actor, on: db)

                // Claim idempotency before touching the coordination store. A
                // concurrent retry then waits for this transaction and replays
                // its result instead of racing its placement reservation.
                let preselectedLocalAgentID: String?
                if pool.mode == .local {
                    do {
                        let instant = try await ClusterClock.read(on: db)
                        let selected = try await VolumeService.selectAndReserveVolumeAgent(
                            sizeBytes: admittedSizeBytes,
                            volumeId: volumeId,
                            agents: localPlacementAgents,
                            memberAgentIds: pool.memberAgentIds,
                            requiresIOLimits: requestsIOLimits,
                            at: instant,
                            coordination: app.coordination, on: db)
                        preselectedLocalAgentID = selected.id?.uuidString
                        reservationAgentID.withLockedValue { $0 = preselectedLocalAgentID }
                    } catch let error as VolumeService.InsufficientHostDisk
                        where error.candidates.isEmpty
                    {
                        preselectedLocalAgentID = nil
                    } catch let error as VolumeService.InsufficientHostDisk {
                        throw Abort(.conflict, reason: error.localizedDescription)
                    }
                } else {
                    preselectedLocalAgentID = nil
                }

                if let sourceSnapshotID {
                    // From here on the volume keeps the files, whatever happens
                    // to the snapshot.
                    volume.sourceExportID = try await VolumeSnapshotExportService.completedExport(
                        ofSnapshot: sourceSnapshotID, on: db)
                    guard volume.sourceExportID != nil else { throw Self.snapshotNotExported }
                }
                try await QuotaEnforcementService.reserveVolume(
                    for: project, environment: environment, size: admittedSizeBytes, on: db)
                // Stamp from PostgreSQL in the accepting transaction so the
                // insert and its convergence budget share one clock. Sample
                // after the admission locks so their wait cannot spend it.
                let acceptedAt = try await ClusterClock.read(on: db)
                volume.extendConvergenceDeadline(
                    by: OperationResourceKind.volume.completionBudgetSeconds(
                        for: isFromExport ? .restore : .create),
                    from: acceptedAt)
                try await volume.save(labelsBy: actor, authorized: labels, on: db)
                let volumeID = try volume.requireID()
                if let preselectedLocalAgentID {
                    guard try await Agent.acceptsNewWork(preselectedLocalAgentID, on: db) else {
                        throw Agent.stoppedTakingNewWork
                    }
                    try await VolumeReplica(
                        volumeID: volumeID,
                        agentId: preselectedLocalAgentID,
                        state: .provisioning
                    ).create(on: db)
                }
                let event = try await ResourceEvent.record(
                    .create, resourceKind: .volume, resourceID: volumeID,
                    actor: actor, on: db)
                let accepted = ResourceMutation.Accepted(
                    mutationID: try event.requireID(), targetGeneration: volume.generation)
                try await IdempotencyService.complete(
                    req.idempotencyContext,
                    actor: actor,
                    resourceKind: .volume,
                    resourceID: volumeID,
                    accepted: accepted,
                    on: db)
                return accepted
            }
        } catch {
            if let reservedAgentID = reservationAgentID.withLockedValue({ $0 }) {
                await app.coordination.releaseReservation(
                    agentId: reservedAgentID,
                    vmId: VolumeService.volumeReservationID(volumeId))
            }
            throw volumeWriteError(error, name: volume.name)
        }
        let preselectedLocalAgentID = reservationAgentID.withLockedValue { $0 }

        // Local placement normally committed its replica in the acceptance
        // transaction above, closing the capacity race before the 202. Ceph
        // and the no-agent local fallback still place asynchronously. In every
        // case a replica has to commit before sync: `DesiredStateAssembler`
        // finds volumes through active replica rows, so an unplaced one is in
        // nobody's desired state. On throw, `dispatch` degrades the volume with
        // the reason.
        req.resourceMutation.dispatch(
            .create, resourceType: Volume.self, resourceID: volumeId,
            targetGeneration: accepted.targetGeneration, agentIDs: [],
            strategy: .placement { @Sendable db in
                let agents = try await Self.eligibleAgents(
                    for: projectId, fromExport: isFromExport, on: db, app: app)
                let instant = try await ClusterClock.read(on: db)
                guard let currentPool = try await StoragePool.find(poolID, on: db) else {
                    throw ResourceMutation.WorkError("The selected storage pool no longer exists")
                }
                switch currentPool.mode {
                case .ceph:
                    try await VolumeService.placeCephVolume(
                        volumeID: volumeId, generation: accepted.targetGeneration,
                        sourceImageID: sourceImageID, requiresIOLimits: requestsIOLimits,
                        pool: currentPool, agents: agents, at: instant, on: db, app: app)
                case .local:
                    if let preselectedLocalAgentID {
                        await app.agentService.ringDesiredStateDoorbell(agentId: preselectedLocalAgentID)
                        return
                    }
                    let selected: Agent
                    do {
                        selected = try await VolumeService.selectAndReserveVolumeAgent(
                            sizeBytes: admittedSizeBytes,
                            volumeId: volumeId,
                            agents: agents,
                            memberAgentIds: currentPool.memberAgentIds,
                            requiresIOLimits: requestsIOLimits,
                            at: instant,
                            coordination: app.coordination, on: db)
                    } catch let error as VolumeService.InsufficientHostDisk
                        where error.candidates.isEmpty
                    {
                        throw ResourceMutation.WorkError(
                            "No agent is available to host this volume: it needs an online, "
                                + "QEMU-capable agent in the volume's local pool that serves its organization.")
                    } catch {
                        throw ResourceMutation.WorkError(error.localizedDescription)
                    }
                    guard let agentId = selected.id?.uuidString else {
                        throw ResourceMutation.WorkError("Selected volume agent has no ID")
                    }
                    do {
                        try await db.transaction { tx in
                            guard try await Agent.acceptsNewWork(agentId, on: tx) else {
                                throw Agent.stoppedTakingNewWork
                            }
                            try await VolumeReplica(
                                volumeID: volumeId, agentId: agentId, state: .provisioning
                            ).create(on: tx)
                        }
                    } catch {
                        await app.coordination.releaseReservation(
                            agentId: agentId,
                            vmId: VolumeService.volumeReservationID(volumeId))
                        throw error
                    }
                    await app.agentService.ringDesiredStateDoorbell(agentId: agentId)
                }
            },
            app: app)

        req.logger.info(
            "Volume creation requested",
            metadata: [
                "volumeId": .string(volumeId.uuidString),
                "name": .string(volume.name),
                "strato.project.id": .string(projectId.uuidString),
                "sizeGB": .stringConvertible(request.sizeGB),
                "sourceImageId": .string(sourceImage?.id?.uuidString ?? ""),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - Get Volume

    /// Get a specific volume by ID
    /// GET /api/volumes/:volumeId
    @Sendable
    func getVolume(req: Request) async throws -> VolumeResponse {
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:read")
        return try await VolumeService.response(for: volume, on: req.db)
    }

    private func volumeWriteError(_ error: any Error, name: String) -> any Error {
        guard DatabaseTransactionFailure.uniqueConstraint(error) == "uq:volumes.project_id+volumes.name"
        else { return error }
        return Abort(.conflict, reason: "A volume named '\(name)' already exists in this project")
    }

    // MARK: - Update Volume

    /// Update a volume's metadata
    /// PUT /api/volumes/:volumeId
    @Sendable
    func updateVolume(req: Request) async throws -> VolumeResponse {
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:update")
        let request = try req.content.decodeValidated(UpdateVolumeRequest.self)

        if let name = request.name {
            volume.name = name
        }
        if let description = request.description {
            volume.description = description
        }
        let labels = try await req.authorizedLabelChange(
            request.labels, of: volume, at: IAMNode(type: .volume, id: volume.requireID()))
        if let annotations = request.annotations { volume.annotations = annotations }

        do {
            try await volume.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)
        } catch {
            throw volumeWriteError(error, name: volume.name)
        }

        req.logger.info(
            "Volume updated",
            metadata: [
                "volumeId": .string(volume.id!.uuidString),
                "name": .string(volume.name),
            ])

        return try await VolumeService.response(for: volume, on: req.db)
    }

    // MARK: - Delete Volume

    /// Delete a volume
    /// DELETE /api/volumes/:volumeId
    @Sendable
    func deleteVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:delete")

        // Only an attached volume is undeletable. Every other state is fair
        // game: deletion is level-triggered now and the agent's teardown is
        // idempotent, so there is no half-finished operation a delete could
        // interrupt into an inconsistent state (which is what issue #644's
        // per-status escape hatches existed to work around).
        guard volume.canDelete else {
            throw Abort(
                .conflict,
                reason: "Volume is attached to a VM and cannot be deleted. Detach it first."
            )
        }

        // Deletion via state sync, exactly like a VM's: desired becomes
        // `.absent`, the volume is stamped with the finalizers its teardown
        // owes, the agent removes the data on its next sync, and the row goes
        // only once the observed report stops listing the volume. Snapshot rows
        // and role bindings are cleaned up by `Volume.reap` at that point, not
        // here — the row has to outlive this request.
        let volumeID = try volume.requireID()
        let app = req.application
        let volumePool = try await VolumeService.pool(of: volume, on: req.db)
        let isCeph = volumePool?.mode == .ceph
        let lostAgentID: UUID?
        if let raw = req.query[String.self, at: "lostAgentId"] {
            guard let id = UUID(uuidString: raw) else { throw Abort(.badRequest, reason: "Invalid lostAgentId") }
            guard let agent = try await Agent.find(id, on: req.db) else { throw Abort(.notFound) }
            try await req.requireAgentAction("agent:manage", on: agent)
            guard !isCeph else { throw Abort(.conflict, reason: "Cannot abandon shared Ceph storage") }
            lostAgentID = id
        } else {
            lostAgentID = nil
        }
        // A never-assigned disk cannot have reached an agent. Its deletion
        // uses direct resolution, with the placement recheck under the row lock.
        let neverPlaced =
            volume.reconcilerAgentId == nil && volume.observedGeneration == 0
            && volume.diskAttachment == nil && volume.attachedAgentId == nil
        if isCeph, !neverPlaced, try await reachableAgentHolding(volume, req: req) == nil {
            throw Abort(.conflict, reason: "No configured Ceph client is online to delete this volume")
        }
        // Every physical copy owes teardown, regardless of replica health or
        // current agent reachability. Offline agents leave the deletion
        // pending rather than silently orphaning bytes.
        let physicalAgentIDs =
            isCeph
            ? volume.reconcilerAgentId.map { [$0] } ?? []
            : try await VolumeService.agentIDsWithPhysicalReplicas(of: volume, on: req.db)
        let strategy: ResourceMutation.Dispatch =
            lostAgentID == nil && !physicalAgentIDs.isEmpty
            ? .stateSync
            : .directResolution { @Sendable db in
                // The initial lookup happens outside ResourceMutation's row
                // lock. Refuse to reap if a placement raced with it, and drive
                // the newly discovered copies through desired-state teardown.
                let racedAgentIDs =
                    isCeph
                    ? volume.reconcilerAgentId.map { [$0] } ?? []
                    : try await VolumeService.agentIDsWithPhysicalReplicas(of: volume, on: db)
                if racedAgentIDs.contains(where: { $0 != lostAgentID?.uuidString }) {
                    for agentID in racedAgentIDs {
                        await app.agentService.ringDesiredStateDoorbell(agentId: agentID)
                    }
                    return
                }
                let outcome: ResourceFinalizerService.ClearOutcome
                do {
                    outcome = try await ResourceFinalizerService.clear(
                        .agentAbsent, from: volume, on: db, app: app)
                } catch {
                    throw ResourceMutation.WorkError(
                        "Failed to delete volume record: \(error.localizedDescription)")
                }
                if case .held(let remaining) = outcome {
                    app.logger.info(
                        "Volume delete is waiting on finalizers other than the agent's",
                        metadata: [
                            "volumeId": .string(volumeID.uuidString),
                            "finalizers": .string(remaining.joined(separator: ",")),
                        ])
                }
                _ = outcome.isRemoved
            }

        let accepted = try await req.resourceMutation.accept(
            .delete, on: volume, actor: actor, dispatch: strategy,
            on: req.db, app: app,
            beforeResourceLock: { db in
                // Serialize with resume and take the agent lock before the volume lock.
                guard let lostAgentID else { return }
                let sql = try db.requireSQL()
                guard
                    try await sql.raw(
                        "SELECT id FROM agents WHERE id = \(bind: lostAgentID) AND administratively_offline FOR UPDATE"
                    ).first() != nil
                else {
                    throw Abort(.conflict, reason: "Force the lost host offline before abandoning its local storage.")
                }
            },
            idempotencyResponseBody: { @Sendable volume, accepted, db in
                try await AcceptedMutation(
                    VolumeService.response(for: volume, on: db), accepted
                ).encodedBody()
            }
        ) { @Sendable db in
            // `accept` refreshes the model after acquiring the row lock. An
            // attach may have committed since the request's initial guard, so
            // deletion must be authorized again against that serialized state.
            guard volume.canDelete else {
                throw Abort(
                    .conflict,
                    reason: "Volume is attached to a VM and cannot be deleted. Detach it first."
                )
            }

            // Volume teardown is scoped to every physical replica, not only
            // the healthy/provisioning set used by generic placement. Stamp
            // before the mark, and never re-stamp a terminating volume: doing
            // so would resurrect a token its participants already cleared.
            if let lostAgentID {
                guard volume.volumeType == .data, volume.reconcilerAgentId == nil, volume.attachedAgentId == nil,
                    try await VolumeService.pool(of: volume, on: db)?.mode != .ceph,
                    try await VolumeService.agentIDsWithPhysicalReplicas(of: volume, on: db) == [lostAgentID.uuidString]
                else {
                    throw Abort(.conflict, reason: "Expected a detached local disk held only by the named lost host.")
                }
                // Persist the waiver even for a pending delete. Keep the replica
                // until reap so deregistration cannot race ahead of cleanup.
                volume.finalizers.removeAll { $0 == ResourceFinalizer.agentAbsent.rawValue }
            } else if !volume.isTerminating {
                let teardownAgentIDs =
                    isCeph
                    ? volume.reconcilerAgentId.map { [$0] } ?? []
                    : try await VolumeService.agentIDsWithPhysicalReplicas(of: volume, on: db)
                volume.finalizers =
                    teardownAgentIDs.isEmpty
                    ? [] : [ResourceFinalizer.agentAbsent.rawValue]
            }
            volume.setDesiredStatus(.absent)
        }

        if let lostAgentID {
            req.logger.warning(
                "Abandoned local volume on lost host without confirming physical deletion",
                metadata: [
                    "volumeId": .string(volumeID.uuidString), "agentId": .string(lostAgentID.uuidString),
                    "actorId": .string(actor.id?.uuidString ?? ""),
                ])
        }
        req.logger.info(
            "Volume deletion requested",
            metadata: ["volumeId": .string(volumeID.uuidString)])

        if let response = accepted.cachedResponse() { return response }
        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - Attach Volume

    /// Attach a volume to a VM
    /// POST /api/volumes/:volumeId/attach
    /// Body: { "vmId": UUID, "deviceName"?: string, "bootOrder"?: int, "readonly"?: bool }
    @Sendable
    func attachVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:attach")
        let request = try req.content.decode(AttachVolumeRequest.self)

        guard volume.volumeType == .data else {
            throw Abort(
                .conflict,
                reason: "Boot-volume attachment is owned by the VM lifecycle")
        }

        guard volume.canAttach else {
            throw Abort(
                .conflict,
                reason: "Volume is already attached to a VM. Detach it first.")
        }

        // Attaching changes the VM, so the caller needs update on it too. An
        // unreachable VM is answered as absent whether it is missing or merely
        // forbidden — see `reachableVM` (issue #881).
        let vm = try await req.reachableVM(request.vmId, action: "vm:update")

        // Permission on both sides isn't enough: a caller holding rights in two
        // projects could otherwise move a volume's data across the project
        // boundary, leaving quota attributed to one project and the consuming
        // workload in another. Same containment rule as VM create applies to
        // networks and security groups (issue #766), answered the same way at
        // every site (issue #777).
        try ProjectContainment.require(
            "Volume", in: volume.$project.id,
            sameProjectAs: "the VM", in: vm.$project.id)

        // Environment-scoped quotas make the environment part of containment,
        // not merely display metadata (STR-181). Letting a development volume
        // attach to a production VM would keep charging the development quota
        // while production consumed the bytes.
        guard volume.environment == vm.environment else {
            throw Abort(
                .badRequest,
                reason:
                    "Volume belongs to environment '\(volume.environment)', but the VM belongs to '\(vm.environment)'. Volumes can only attach within the same environment."
            )
        }

        // IMPORTANT: Check that VM is QEMU type - volumes not supported for Firecracker
        guard vm.hypervisorType == .qemu else {
            throw Abort(
                .badRequest,
                reason:
                    "Volume operations are not supported for Firecracker VMs. Firecracker only supports a single root disk."
            )
        }

        // Pool-aware reachability guard: the VM's agent must be able to reach
        // the volume's data. For a `local` pool that means the agent holding
        // the volume's single replica — identical to the old same-hypervisor
        // check; Ceph pools require a healthy client in the same site.
        //
        // Enforced synchronously, at accept time, rather than left for the
        // reconciler to discover: a `400` now is a far better answer than a
        // `202` that degrades a minute later, and the same-agent constraint is
        // a fact about the request, not about convergence.
        guard let poolForAttachment = try await volume.$pool.get(on: req.db) else {
            throw Abort(.internalServerError, reason: "Volume references a missing storage pool")
        }
        // A device name from the request body becomes a hypervisor object id,
        // so it is validated here rather than at the point it would otherwise
        // fail — an opaque hot-plug rejection, or a recorded attachment that
        // breaks the guest's next boot (STR-129).
        let requestedDeviceName: VolumeDeviceName? = try request.deviceName.map {
            guard let name = VolumeDeviceName($0) else {
                throw Abort(.badRequest, reason: InvalidVolumeDeviceName(rawValue: $0).description)
            }
            return name
        }

        let readonly = request.readonly ?? false
        let blockMode = request.blockMode
        let bootOrder = request.bootOrder
        let vmID = try vm.requireID()
        let project = try await volume.project(on: req.db)

        let attachmentPoolMode = poolForAttachment.mode
        let previousReconciler = volume.reconcilerAgentId
        let accepted = try await req.resourceMutation.accept(
            .attach, on: volume, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable tx in
            // A cloned or image-backed volume is materialized at the source's
            // virtual size, which can exceed the size the caller requested.
            // Wait until the owning agent has measured it, then reserve any
            // excess before attachment gives a guest the chance to grow the
            // sparse file. Raising the desired size in the same transaction
            // also turns the agent's refused shrink into a convergent no-op.
            if volume.$sourceImage.id != nil || volume.$sourceVolume.id != nil {
                guard volume.observedSizeBytes != nil else {
                    throw Abort(
                        .conflict,
                        reason:
                            "Volume is still being materialized from its source. Wait for its size to be reported before attaching it."
                    )
                }
            }
            if let materializedSize = volume.observedSizeBytes, materializedSize > volume.size {
                guard materializedSize <= WorkloadSizeLimits.maxDiskBytes else {
                    throw Abort(
                        .conflict,
                        reason:
                            "The materialized volume is larger than the maximum supported volume size."
                    )
                }
                try await QuotaEnforcementService.reserveVolumeResize(
                    for: project, environment: volume.environment,
                    sizeDelta: materializedSize - volume.size,
                    reason: "the materialized volume", on: tx)
                volume.size = materializedSize
            }

            // The desired attachment, and nothing else. There is no
            // `.attaching` status to set and revert: the agent reports what it
            // realized, and `conditions` is what a client watches.
            //
            // Choosing the device name belongs *here*, inside the mutation's
            // transaction and under the per-VM advisory lock, not before it:
            // generating the next free `disk<N>` is a read-then-write, and two
            // attaches that read before either wrote both picked the same slot
            // (STR-129).
            try await VolumeAttachmentService.claim(
                volume, to: vm,
                deviceName: requestedDeviceName,
                bootOrder: bootOrder,
                readonly: readonly,
                on: tx)
            if let blockMode {
                volume.blockMode = blockMode
                try await volume.save(on: tx)
            }

            // `claim` locks and refreshes the VM row. Resolve reachability only
            // after that refresh: placement may have moved while this request
            // was waiting for the volume/attachment locks.
            let replicaAgentIds = try await VolumeService.agentIDs(holding: volume, on: tx)
            let instant = try await ClusterClock.read(on: tx)
            guard let currentPool = try await volume.$pool.get(on: tx) else {
                throw Abort(.internalServerError, reason: "Volume references a missing storage pool")
            }
            if let vmHypervisorID = vm.hypervisorId {
                guard let vmAgentID = UUID(uuidString: vmHypervisorID),
                    let vmAgent = try await Agent.find(vmAgentID, on: tx)
                else {
                    throw Abort(.conflict, reason: "VM's assigned agent no longer exists")
                }
                guard
                    StoragePool.agentCanReach(
                        agent: vmAgent, pool: currentPool,
                        replicaAgentIds: replicaAgentIds, at: instant)
                else {
                    throw Abort(
                        .badRequest,
                        reason:
                            "Volume is not reachable from the VM's agent. Volume is on '\(replicaAgentIds.joined(separator: ", "))', VM is on '\(vmHypervisorID)'"
                    )
                }
                if volume.ioLimits != nil, !vmAgent.supportsVolumeIOLimits(at: instant) {
                    throw Abort(
                        .conflict,
                        reason:
                            "The VM's agent does not support per-volume I/O limits; remove the policy or move the VM to a capable QEMU agent."
                    )
                }
            } else if attachmentPoolMode == .ceph {
                throw Abort(.conflict, reason: "Ceph attachment requires a placed VM")
            }

            if attachmentPoolMode == .ceph {
                guard let vmHost = vm.hypervisorId else {
                    throw Abort(.conflict, reason: "Ceph attachment requires a placed VM")
                }
                if let currentReconciler = volume.reconcilerAgentId,
                    currentReconciler != vmHost,
                    !volume.isConverged
                {
                    throw Abort(
                        .conflict,
                        reason:
                            "The previous Ceph detach has not converged on its current client. "
                            + "Wait for the volume's observed generation before attaching it on another host.")
                }
                volume.reconcilerAgentId = vmHost
            }
        }

        if attachmentPoolMode == .ceph,
            let previousReconciler,
            previousReconciler != volume.reconcilerAgentId
        {
            await req.application.agentService.ringDesiredStateDoorbell(agentId: previousReconciler)
        }

        req.logger.info(
            "Volume attachment requested",
            metadata: [
                "volumeId": .string(volume.id!.uuidString),
                "strato.vm.id": .string(vmID.uuidString),
                "deviceName": .string(volume.deviceName ?? ""),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - Detach Volume

    /// Detach a volume from a VM
    /// POST /api/volumes/:volumeId/detach
    @Sendable
    func detachVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:detach")

        guard volume.volumeType == .data else {
            throw Abort(
                .conflict,
                reason: "A VM's canonical boot volume cannot be detached independently")
        }

        guard volume.canDetach, let vmId = volume.$vm.id else {
            throw Abort(.conflict, reason: "Volume is not attached to any VM")
        }

        // Fetch the VM
        guard let vm = try await VM.find(vmId, on: req.db) else {
            throw Abort(.notFound, reason: "VM not found")
        }

        // Check that VM is QEMU type - volumes not supported for Firecracker
        guard vm.hypervisorType == .qemu else {
            throw Abort(
                .badRequest,
                reason:
                    "Volume operations are not supported for Firecracker VMs. Firecracker only supports a single root disk."
            )
        }

        let accepted = try await req.resourceMutation.accept(
            .detach, on: volume, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            // Asked again now that the row is locked: an identical request may
            // have detached the volume, or it may be on another VM by now.
            guard volume.$vm.id == vmId else {
                throw Abort(.conflict, reason: "Volume is not attached to any VM")
            }
            // Every attachment column at once, through the one function that
            // owns the transition, so the row can never come to rest describing
            // half an attachment (STR-129).
            VolumeAttachmentService.clearAttachment(
                volume,
                at: try await ClusterClock.read(on: db),
                preservingObservedOwner: true)
        }

        req.logger.info(
            "Volume detachment requested",
            metadata: [
                "volumeId": .string(volume.id!.uuidString),
                "strato.vm.previous.id": .string(vmId.uuidString),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - Resize Volume

    /// Resize a volume (increase size only)
    /// POST /api/volumes/:volumeId/resize
    /// Body: { "sizeGB": int }
    @Sendable
    func resizeVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:update")
        let request = try req.content.decode(ResizeVolumeRequest.self)

        // Grow-only, but no longer detach-only (STR-19). Whether an attached
        // volume is grown under the running guest or by the offline path is the
        // agent's decision, because only it knows whether a process holds the
        // image open. What is left to refuse here is a volume with no size to
        // converge on at all.
        guard volume.canResize else {
            throw Abort(.conflict, reason: "Volume is being deleted and cannot be resized.")
        }

        // Validate the requested size before converting, so an oversized value
        // returns 400 rather than reaching the GiB→bytes conversion as an
        // out-of-range operand. (The "must be larger" guard below only fires
        // after conversion, so it cannot be relied on to catch overflow.)
        guard request.sizeGB > 0 else {
            throw Abort(.badRequest, reason: "'sizeGB' must be positive")
        }
        guard request.sizeGB <= Volume.maxSizeGB else {
            throw Abort(
                .badRequest,
                reason: "'sizeGB' exceeds the maximum volume size of \(Volume.maxSizeGB) GiB")
        }
        guard let newSizeBytes = request.sizeGB.gbToBytes else {
            throw Abort(.badRequest, reason: "'sizeGB' is too large")
        }

        // Validate new size is larger. Shrinking truncates the guest's
        // filesystem, so the agent refuses it permanently too — this is the
        // early, legible half of that refusal.
        guard newSizeBytes > volume.size else {
            throw Abort(
                .badRequest,
                reason: "New size (\(request.sizeGB) GB) must be larger than current size (\(volume.sizeGB) GB)")
        }

        guard try await reachableAgentHolding(volume, req: req) != nil else {
            throw Abort(.conflict, reason: "Volume is not provisioned on any hypervisor")
        }
        try await CephCapacityAdmission.requireHeadroom(
            in: try await VolumeService.pool(of: volume, on: req.db), for: "a volume resize",
            on: req.db, logger: req.logger)

        let previousSize = volume.size
        let project = try await volume.project(on: req.db)
        let environment = volume.environment
        let accepted = try await req.resourceMutation.accept(
            .resize, on: volume, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            // Re-check against the row under the lock, not the one the request
            // read: `lockAndRefresh` adopts the committed size, so a resize that
            // landed in between is visible here and this one may now be a
            // shrink. The guard above cannot see that race.
            guard newSizeBytes > volume.size else {
                throw Abort(
                    .conflict,
                    reason:
                        "The volume was resized to \(volume.sizeGB) GB while this request was in flight; a resize must grow it."
                )
            }
            // Only the delta, and *before* the size write below, so the resync
            // baseline still reflects the old size — the `reserveVMResize`
            // contract (STR-181). `accept` runs this inside its transaction,
            // after locking the row, so a rejection unwinds the whole mutation.
            try await QuotaEnforcementService.reserveVolumeResize(
                for: project, environment: environment,
                sizeDelta: newSizeBytes - volume.size, on: db)
            // The size on the row is the *desired* size from here on. The agent
            // grows the disk and confirms by generation, which is what makes a
            // resize whose sync was dropped simply happen on the next one.
            volume.size = newSizeBytes
        }

        req.logger.info(
            "Volume resize requested",
            metadata: [
                "volumeId": .string(volume.id!.uuidString),
                "previousSizeGB": .stringConvertible(Double(previousSize) / 1024.0 / 1024.0 / 1024.0),
                "newSizeGB": .stringConvertible(request.sizeGB),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - I/O Limits

    /// Validates a requested pair of I/O ceilings (STR-19).
    ///
    /// Zero is a `400`, not "unlimited". QEMU — and libvirt's `<iotune>` — spell
    /// unlimited as zero, so accepting it would make a typo indistinguishable
    /// from a deliberate removal, on the one setting where the difference is
    /// "this tenant is capped" versus "this tenant is not". Omit the field to
    /// clear a cap; there is exactly one way to say uncapped.
    private static func validateIOLimits(iopsTotal: Int64?, bpsTotal: Int64?) throws {
        if let iops = iopsTotal {
            guard iops > 0, iops <= Volume.maxIOPSTotal else {
                throw Abort(
                    .badRequest,
                    reason:
                        "'iopsTotal' must be between 1 and \(Volume.maxIOPSTotal); omit it to remove the cap")
            }
        }
        if let bps = bpsTotal {
            guard bps > 0, bps <= Volume.maxBPSTotal else {
                throw Abort(
                    .badRequest,
                    reason: "'bpsTotal' must be between 1 and \(Volume.maxBPSTotal); omit it to remove the cap")
            }
        }
    }

    /// Replace a volume's absolute I/O ceilings
    /// POST /api/volumes/:volumeId/io-limits
    /// Body: { "iopsTotal"?: int, "bpsTotal"?: int }
    ///
    /// A full replacement: an omitted field clears that cap. Answers `202` and
    /// converges only after the capable owning agent reads the replacement back
    /// from libvirt.
    @Sendable
    func setIOLimits(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:update")
        let request = try req.content.decode(SetVolumeIOLimitsRequest.self)

        guard volume.desiredStatus == .present else {
            throw Abort(.conflict, reason: "Volume is being deleted and its I/O limits cannot be changed.")
        }

        try Self.validateIOLimits(iopsTotal: request.iopsTotal, bpsTotal: request.bpsTotal)

        guard let agentID = try await reachableAgentHolding(volume, req: req) else {
            throw Abort(.conflict, reason: "Volume is not provisioned on any hypervisor")
        }
        let requestsIOLimits = request.iopsTotal != nil || request.bpsTotal != nil
        if requestsIOLimits {
            try await Self.requireQEMUAttachment(for: volume, on: req.db)
            let instant = try await ClusterClock.read(on: req.db)
            guard let agent = await req.application.agentService.getAgentInfo(agentID),
                agent.supportsVolumeIOLimits(at: instant)
            else {
                throw Abort(
                    .conflict,
                    reason:
                        "The volume's agent does not support per-volume I/O limits; move it to a capable QEMU agent before setting this policy."
                )
            }
        }

        let accepted = try await req.resourceMutation.accept(
            .throttle, on: volume, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            // The holder can change while this request waits for the volume's
            // mutation lock (notably a Ceph attach). Re-check from the locked,
            // refreshed row so the preflight above cannot authorize a policy
            // that is then committed onto a different unsupported agent.
            if requestsIOLimits {
                try await Self.requireQEMUAttachment(for: volume, on: db)
                guard
                    let currentAgentID = try await VolumeService.agentIDs(
                        holding: volume, on: db
                    ).first,
                    let currentAgentUUID = UUID(uuidString: currentAgentID),
                    let currentAgent = try await Agent.find(currentAgentUUID, on: db)
                else {
                    throw Abort(
                        .conflict,
                        reason:
                            "The volume's current agent does not support per-volume I/O limits."
                    )
                }
                let instant = try await ClusterClock.read(on: db)
                guard currentAgent.supportsVolumeIOLimits(at: instant) else {
                    throw Abort(
                        .conflict,
                        reason:
                            "The volume's current agent does not support per-volume I/O limits."
                    )
                }
            }
            // The requested pair is desired state from here on; the applied
            // pair is only ever written by an agent's observed report.
            volume.iopsTotal = request.iopsTotal
            volume.bpsTotal = request.bpsTotal
        }

        req.logger.info(
            "Volume I/O limits requested",
            metadata: [
                "volumeId": .string(volume.id!.uuidString),
                "iopsTotal": .string(request.iopsTotal.map(String.init) ?? "uncapped"),
                "bpsTotal": .string(request.bpsTotal.map(String.init) ?? "uncapped"),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    /// A capable agent can host both backends, so its QEMU capability does not
    /// prove that an attached Firecracker volume can enforce this policy.
    private static func requireQEMUAttachment(for volume: Volume, on db: any Database) async throws {
        guard let vmID = volume.$vm.id else { return }
        guard let vm = try await VM.find(vmID, on: db) else {
            throw Abort(.conflict, reason: "The volume's attached VM no longer exists")
        }
        guard vm.hypervisorType == .qemu else {
            throw Abort(
                .conflict,
                reason: "Per-volume I/O limits are not supported for Firecracker VMs.")
        }
    }

    // MARK: - Create Snapshot

    /// An attached clone source in a local pool can be read safely only while
    /// the owning VM is both observed and desired stopped. Checking both closes the start/stop
    /// convergence window; desired state also carries the VM id so the agent
    /// holds that VM's reconciliation lane for the entire copy. A Ceph clone
    /// starts from an RBD snapshot, which needs no stopped VM.
    private func requireReadableCloneSource(
        _ volume: Volume, in pool: StoragePool?, agentID: String, on db: any Database
    ) async throws {
        guard volume.$vm.id != nil else { return }
        if pool?.mode == .ceph,
            try await VolumeService.agent(
                agentID, offers: AgentProtocolCompatibility.cephLiveClone, on: db)
        {
            return
        }
        try await requireStoppedVM(of: volume, to: "cloned", on: db)
    }

    private func requireStoppedVM(of volume: Volume, to verb: String, on db: any Database) async throws {
        guard let vmID = volume.$vm.id else { return }
        guard let vm = try await VM.find(vmID, on: db) else {
            throw Abort(.conflict, reason: "The volume's attached VM no longer exists")
        }
        guard vm.desiredStatus == .shutdown, vm.status == .shutdown || vm.status == .created else {
            throw Abort(
                .conflict,
                reason: "An attached volume can be \(verb) only while its VM is shut down")
        }
    }

    /// Create a snapshot of a volume
    /// POST /api/volumes/:volumeId/snapshot
    /// Body: { "name": string, "description"?: string, "ttlSeconds"?: int,
    ///         "labels"?: object, "annotations"?: object }
    ///
    /// Declarative since ADR 0001 stage 8 (STR-150): `202`, and the client
    /// polls the snapshot's own `conditions`. The volume itself no longer moves
    /// through a `.snapshotting` status — a snapshot is its own resource now,
    /// so nothing has to be borrowed from the volume's status to represent it,
    /// and nothing has to be restored afterwards on a failure path.
    @Sendable
    func createSnapshot(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:snapshot")
        let request = try req.content.decodeValidated(CreateSnapshotRequest.self)

        let pool = try await VolumeService.pool(of: volume, on: req.db)
        let liveVM = pool?.mode != .ceph && request.consistency == "crashConsistent" ? volume.$vm.id : nil
        if liveVM == nil { try Self.requireSnapshottable(volume, in: pool) }

        // The agent is *recorded* on the snapshot rather than re-derived per
        // request: a desired entry has to appear in exactly one agent's sync,
        // and a volume that moves must not silently orphan its snapshots into
        // another host's tombstone set.
        guard let agentId = try await reachableAgentHolding(volume, req: req) else {
            throw Abort(.conflict, reason: "Volume is not provisioned on any hypervisor")
        }
        if pool?.mode != .ceph {
            try await SnapshotArtifactMutation.requireCaptureCapableAgent(
                agentId, kind: .volumeSnapshot, app: req.application)
        }
        // An RBD snapshot is near-free when taken but pins every block the
        // volume later overwrites, so it is a new commitment like a create.
        try await CephCapacityAdmission.requireHeadroom(
            in: pool, for: "a new snapshot", on: req.db, logger: req.logger)

        let labels = try await req.authorizedCopyLabels(
            request.labels, of: volume, from: volume.$project.id,
            in: IAMNode(type: .project, id: volume.$project.id), creatingWith: "volume:snapshot",
            on: IAMNode(type: .volume, id: volume.requireID()))

        let snapshot = VolumeSnapshot(
            name: request.name,
            description: request.description ?? "",
            volumeID: try volume.requireID(),
            projectID: volume.$project.id,
            environment: volume.environment,
            size: volume.size,
            agentId: agentId,
            expiresAt: nil,
            createdByID: req.actingUserID
        )
        snapshot.annotations = request.annotations ?? volume.annotations
        snapshot.liveBackupVMID = liveVM
        // All supported capture mechanisms provide at least a disk crash point.
        // No current implementation quiesces guest filesystems.
        snapshot.captureConsistency = "crashConsistent"

        let project = try await volume.project(on: req.db)

        // The snapshot row and its attribution event commit together, behind the storage
        // reservation, which admits against the parent volume's *whole* size
        // (STR-181): an overlay grows toward it with no API call to refuse along
        // the way, so the pool has to be able to absorb it fully grown.
        let accepted = try await req.db.transaction { db -> ResourceMutation.Accepted in
            try await IdempotencyService.reserve(
                req.idempotencyContext, actor: actor, on: db)
            // Asked again of the row as it is now that no delete, attach,
            // resize or move of its VM can change it before the insert.
            guard try await volume.lockAndRefresh(on: db) else {
                throw Abort(.notFound, reason: "Volume no longer exists")
            }
            try volume.requireNotTerminating()
            try await VMMigrationFreeze.requireSettled(volume, on: db)
            if let liveVM {
                try await Self.requireLiveBackup(volume, vmID: liveVM, agentID: agentId, on: db)
            } else {
                try Self.requireSnapshottable(volume, in: pool)
            }
            snapshot.size = volume.size
            try await QuotaEnforcementService.reserveSnapshotStorage(
                for: project, environment: volume.environment, size: volume.size, on: db)
            let acceptedAt = try await ClusterClock.read(on: db)
            snapshot.expiresAt = try SnapshotRetention.expiry(
                requested: request.ttlSeconds,
                defaultTTLSeconds: req.controlPlaneConfiguration.optionalInt(
                    .snapshotDefaultTTLSeconds),
                from: acceptedAt)
            snapshot.extendConvergenceDeadline(
                by: OperationResourceKind.volumeSnapshot.completionBudgetSeconds(for: .create),
                from: acceptedAt)
            do {
                try await snapshot.save(labelsBy: actor, authorized: labels, on: db)
            } catch
                where DatabaseTransactionFailure.uniqueConstraint(error)
                == "uq:volume_snapshots.volume_id+volume_snapshots.name"
            {
                throw Abort(
                    .conflict, reason: "A snapshot named '\(snapshot.name)' of this volume already exists")
            }
            return try await SnapshotArtifactMutation.recordCapture(
                snapshot, actor: actor, idempotencyContext: req.idempotencyContext, on: db)
        }

        try SnapshotArtifactMutation.dispatchCapture(snapshot, app: req.application)

        let snapshotID = try snapshot.requireID()
        let volumeID = try volume.requireID()
        req.logger.info(
            "Volume snapshot accepted",
            metadata: [
                "snapshotId": .string(snapshotID.uuidString),
                "volumeId": .string(volumeID.uuidString),
                "name": .string(snapshot.name),
            ])

        return try AcceptedMutation(SnapshotResponse(from: snapshot), accepted).acceptedResponse()
    }

    /// The volume is locked first, then the VM, as in migration admission.
    private static func requireLiveBackup(_ volume: Volume, vmID: UUID, agentID: String, on db: any Database)
        async throws
    {
        guard volume.$vm.id == vmID, volume.status == .attached, volume.isConverged,
            volume.attachedAgentId == agentID, volume.restoreSnapshotID == nil, !volume.readonly,
            let vm = try await VM.find(vmID, on: db), try await vm.lockAndRefresh(on: db),
            vm.hypervisorId == agentID, vm.hypervisorType == .qemu, vm.isConverged,
            vm.status == .running, vm.desiredStatus == .running,
            let id = UUID(uuidString: agentID),
            try await AgentProtocolSession.load(agentID: id, on: db).agreement.capabilities.contains(
                AgentProtocolCompatibility.liveVolumeBackup)
        else {
            throw Abort(.conflict, reason: "Live backup requires a settled running QEMU VM on a capable agent")
        }
        try await VMMigrationFreeze.requireSettled(vmID: vmID, on: db)
        let checkpoints = try await VMSnapshot.query(on: db).filter(\.$vm.$id == vmID).all()
        guard checkpoints.allSatisfy({ $0.isConverged }) else {
            throw Abort(.conflict, reason: "A checkpoint operation is pending")
        }
    }

    private static func requireSnapshottable(_ volume: Volume, in pool: StoragePool?) throws {
        guard volume.canSnapshot(in: pool?.mode ?? .local) else {
            if volume.$vm.id != nil, pool?.mode != .ceph {
                throw Abort(
                    .conflict,
                    reason: "Attached volumes cannot be snapshotted; detach the volume first")
            }
            throw Abort(
                .conflict,
                reason: "Volume cannot be snapshotted in status '\(volume.status.rawValue)'. Must be 'available'"
            )
        }
    }

    // MARK: - Clone Volume

    /// Clone a volume
    /// POST /api/volumes/:volumeId/clone
    /// Body: { "name": string, "description"?: string,
    ///         "labels"?: object, "annotations"?: object }
    @Sendable
    func cloneVolume(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sourceVolume = try await fetchVolumeWithAction(req: req, action: "volume:clone")
        let request = try req.content.decodeValidated(CloneVolumeRequest.self)

        // Cloning reads the source's bytes, which is why it keeps a converged
        // requirement the other verbs dropped: copying a volume whose own
        // create is still writing it yields a torn image, and unlike a resize
        // that cannot be re-driven into correctness. An attached source in a
        // local pool is additionally required to be stopped and is serialized
        // with that VM by the desired-state create strategy.
        guard sourceVolume.canClone else {
            throw Abort(
                .conflict,
                reason: "Volume is not ready to be cloned; wait for it to finish converging."
            )
        }

        guard let sourceAgentId = try await reachableAgentHolding(sourceVolume, req: req) else {
            throw Abort(.conflict, reason: "Source volume is not provisioned on any hypervisor")
        }
        let sourceAgentIds = [sourceAgentId]
        let sourcePool = try await VolumeService.pool(of: sourceVolume, on: req.db)
        try await requireReadableCloneSource(
            sourceVolume, in: sourcePool, agentID: sourceAgentId, on: req.db)
        let sourceIsCeph = sourcePool?.mode == .ceph
        try await CephCapacityAdmission.requireHeadroom(
            in: sourcePool, for: "a new clone", on: req.db, logger: req.logger)

        let labels = try await req.authorizedCopyLabels(
            request.labels, of: sourceVolume, from: sourceVolume.$project.id,
            in: IAMNode(type: .project, id: sourceVolume.$project.id), creatingWith: "volume:clone",
            on: IAMNode(type: .volume, id: sourceVolume.requireID()))

        // The clone is materialized on the source's agent — a clone reads the
        // source's file, so the two must be co-located — and therefore lives in
        // the source's pool and is placed at create time rather than scheduled.
        let newVolumeID = UUID()
        let newVolume = Volume(
            id: newVolumeID,
            name: request.name,
            description: request.description ?? "Clone of \(sourceVolume.name)",
            projectID: sourceVolume.$project.id,
            environment: sourceVolume.environment,
            size: sourceVolume.size,
            format: sourceVolume.format,
            // A clone is independent data storage. Only VM creation may mint a
            // canonical boot volume and attach it as disk0.
            volumeType: .data,
            status: .creating,
            createdByID: req.actingUserID,
            poolID: sourceVolume.$pool.id,
            sourceVolumeID: sourceVolume.id,
            blockMode: sourceVolume.blockMode
        )
        newVolume.annotations = request.annotations ?? sourceVolume.annotations
        newVolume.setDesiredStatus(.present)
        newVolume.generation = 1
        if sourceIsCeph {
            newVolume.reconcilerAgentId = sourceAgentIds.first
        }

        let sourceProject = try await sourceVolume.project(on: req.db)
        let localPlacementAgents =
            sourceIsCeph ? [] : await req.application.agentService.getAgentList()
        // Same create-only transaction as the ordinary volume path: reserve
        // the clone's full storage footprint first, then make generation 1 and
        // attribution visible together.
        let accepted: ResourceMutation.Accepted
        let reservationAgentID = NIOLockedValueBox<String?>(nil)
        do {
            accepted = try await req.db.transaction { db -> ResourceMutation.Accepted in
                try await IdempotencyService.reserve(
                    req.idempotencyContext, actor: actor, on: db)

                // The source before the quota, in the order a snapshot of it and
                // a resize take them. The insert below refers to the source.
                guard try await Volume.keepRow(sourceVolume.requireID(), on: db) else {
                    throw Abort(.notFound, reason: "Volume no longer exists")
                }

                let reservedLocalAgentID: String?
                if sourceIsCeph {
                    reservedLocalAgentID = nil
                } else {
                    do {
                        let instant = try await ClusterClock.read(on: db)
                        _ = try await VolumeService.selectAndReserveVolumeAgent(
                            sizeBytes: sourceVolume.size,
                            volumeId: newVolumeID,
                            agents: localPlacementAgents,
                            memberAgentIds: [sourceAgentId],
                            at: instant,
                            coordination: req.application.coordination, on: db)
                        reservedLocalAgentID = sourceAgentId
                        reservationAgentID.withLockedValue { $0 = sourceAgentId }
                    } catch let error as VolumeService.InsufficientHostDisk {
                        throw Abort(.conflict, reason: error.localizedDescription)
                    }
                }

                try await QuotaEnforcementService.reserveVolume(
                    for: sourceProject, environment: sourceVolume.environment,
                    size: sourceVolume.size, on: db)
                let acceptedAt = try await ClusterClock.read(on: db)
                newVolume.extendConvergenceDeadline(
                    by: OperationResourceKind.volume.completionBudgetSeconds(for: .create),
                    from: acceptedAt)
                try await Agent.requirePlacementTarget(sourceAgentId, on: db)
                try await newVolume.save(labelsBy: actor, authorized: labels, on: db)
                if let reservedLocalAgentID {
                    try await VolumeReplica(
                        volumeID: newVolumeID,
                        agentId: reservedLocalAgentID,
                        state: .provisioning
                    ).create(on: db)
                }
                let event = try await ResourceEvent.record(
                    .create, resourceKind: .volume, resourceID: newVolumeID,
                    actor: actor, on: db)
                let accepted = ResourceMutation.Accepted(
                    mutationID: try event.requireID(), targetGeneration: newVolume.generation)
                try await IdempotencyService.complete(
                    req.idempotencyContext,
                    actor: actor,
                    resourceKind: .volume,
                    resourceID: newVolumeID,
                    accepted: accepted,
                    on: db)
                return accepted
            }
        } catch {
            if let reservedAgentID = reservationAgentID.withLockedValue({ $0 }) {
                await req.application.coordination.releaseReservation(
                    agentId: reservedAgentID,
                    vmId: VolumeService.volumeReservationID(newVolumeID))
            }
            throw volumeWriteError(error, name: newVolume.name)
        }

        // The clone is a create *strategy* on the new volume's desired entry,
        // not an operation on the source (ADR 0001 stage 5). The source is
        // therefore never marked busy and never has to be restored afterwards —
        // it is simply read, by an agent that already holds it.
        let app = req.application
        req.resourceMutation.dispatch(
            .create, resourceType: Volume.self, resourceID: newVolumeID,
            targetGeneration: accepted.targetGeneration, agentIDs: sourceAgentIds,
            strategy: .placement { @Sendable db in
                for agentId in sourceAgentIds {
                    await app.agentService.ringDesiredStateDoorbell(agentId: agentId)
                }
            },
            app: app)

        req.logger.info(
            "Volume clone requested",
            metadata: [
                "sourceVolumeId": .string(sourceVolume.id!.uuidString),
                "newVolumeId": .string(newVolumeID.uuidString),
                "name": .string(newVolume.name),
            ])

        return try await AcceptedMutation(
            VolumeService.response(for: newVolume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - List Snapshots

    /// List snapshots in one project without requiring clients to fan out over
    /// every parent volume.
    /// GET /api/volume-snapshots?project_id=...
    @Sendable
    func listProjectSnapshots(req: Request) async throws -> PagedResponse<SnapshotResponse> {
        let paging = try ListPaging.decode(from: req)
        guard let projectID = req.query[UUID.self, at: "project_id"] else {
            throw Abort(.badRequest, reason: "'project_id' is required")
        }
        try await req.authorize(
            "project:read", on: IAMNode(type: .project, id: projectID), "You don't have access to this project")

        let snapshots = try await VolumeSnapshot.query(on: req.db)
            .filter(\.$project.$id == projectID)
            .filter(req.metadataFilters())
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .all()

        let volumeNodes = Set(
            snapshots.map { IAMNode(type: .volume, id: $0.$volume.id) })
        let readableVolumes = try await req.canFilter(
            "volume:read", on: Array(volumeNodes))
        let visibleSnapshots = snapshots.filter {
            readableVolumes.contains(IAMNode(type: .volume, id: $0.$volume.id))
        }

        return paging.page(visibleSnapshots.map { SnapshotResponse(from: $0) })
    }

    /// List all snapshots for a volume
    /// GET /api/volumes/:volumeId/snapshots
    /// Query params: limit/offset (optional) — select the page.
    @Sendable
    func listSnapshots(req: Request) async throws -> PagedResponse<SnapshotResponse> {
        let paging = try ListPaging.decode(from: req)
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:read")

        let snapshots = try await VolumeSnapshot.query(on: req.db)
            .filter(\.$volume.$id == volume.id!)
            .filter(req.metadataFilters())
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .all()

        return paging.page(snapshots.map { SnapshotResponse(from: $0) })
    }

    // MARK: - Delete Snapshot

    /// Delete a snapshot
    /// DELETE /api/volumes/:volumeId/snapshots/:snapshotId
    ///
    /// Marks the snapshot absent and stamps the finalizers its teardown owes.
    /// The row outlives this request: it goes only once the owning agent's
    /// observed report stops listing the artifact (STR-150).
    @Sendable
    func deleteSnapshot(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:read")

        let snapshot = try await fetchSnapshot(req: req, of: volume)
        let snapshotId = try snapshot.requireID()

        try await req.authorize(
            "volume:snapshot", on: IAMNode(type: .volumeSnapshot, id: snapshotId),
            "You don't have permission to delete this snapshot")

        let accepted = try await SnapshotArtifactMutation.delete(
            snapshot, actor: actor,
            idempotencyContext: req.idempotencyContext,
            idempotencyResponseBody: { @Sendable snapshot, accepted, _ in
                try AcceptedMutation(SnapshotResponse(from: snapshot), accepted).encodedBody()
            },
            on: req.db, app: req.application)

        req.logger.info(
            "Volume snapshot deletion requested",
            metadata: [
                "snapshotId": .string(snapshotId.uuidString),
                "volumeId": .string(volume.id!.uuidString),
            ])

        if let response = accepted.cachedResponse() { return response }
        return try AcceptedMutation(SnapshotResponse(from: snapshot), accepted).acceptedResponse()
    }

    // MARK: - Update Snapshot

    /// PUT /api/volumes/:volumeId/snapshots/:snapshotId
    /// Body: { "labels"?: object, "annotations"?: object }
    @Sendable
    func updateSnapshot(req: Request) async throws -> SnapshotResponse {
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:read")
        let snapshot = try await fetchSnapshot(req: req, of: volume)
        try await req.authorize(
            "volume:snapshot", on: IAMNode(type: .volumeSnapshot, id: snapshot.requireID()))
        try await req.updateLabels(of: snapshot)
        return SnapshotResponse(from: snapshot)
    }

    // MARK: - Restore Snapshot

    /// Put a volume's data back to one of its snapshots
    /// POST /api/volumes/:volumeId/snapshots/:snapshotId/restore
    ///
    /// Everything written since the snapshot is lost; its other snapshots stay.
    /// The permission is asked on the volume, whose data this replaces, and not
    /// on the snapshot, which only supplies it.
    @Sendable
    func restoreSnapshot(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:restore")
        let snapshot = try await fetchSnapshot(req: req, of: volume)
        let volumeID = try volume.requireID()
        let snapshotID = try snapshot.requireID()

        guard volume.canRestore else {
            throw Abort(
                .conflict, reason: "Volume cannot be restored in status '\(volume.status.rawValue)'")
        }
        guard let agentID = try await reachableAgentHolding(volume, req: req) else {
            throw Abort(.conflict, reason: "Volume is not provisioned on any hypervisor")
        }
        guard
            try await VolumeService.agent(
                agentID, offers: AgentProtocolCompatibility.volumeRestore, on: req.db)
        else {
            throw Abort(
                .conflict, reason: "The volume's agent cannot restore snapshots yet; update the agent first")
        }
        let pool = try await VolumeService.pool(of: volume, on: req.db)
        if pool?.mode != .ceph, snapshot.agentId != agentID {
            throw Abort(.conflict, reason: "The snapshot is on another hypervisor than the volume")
        }
        // The other snapshots keep every block that the restore replaces.
        try await CephCapacityAdmission.requireHeadroom(
            in: pool, for: "a restore", on: req.db, logger: req.logger)

        let isLocal = pool?.mode != .ceph
        let accepted = try await req.resourceMutation.accept(
            .restore, on: volume, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            // Everything here can change until the volume's row is locked.
            guard volume.canRestore else {
                throw Abort(
                    .conflict, reason: "Volume cannot be restored in status '\(volume.status.rawValue)'")
            }
            // An attach can hand a Ceph volume to its VM's host, and that agent
            // may not know restores.
            guard isLocal || volume.reconcilerAgentId == agentID else {
                throw Abort(.conflict, reason: "The volume just moved to another hypervisor; try again")
            }
            try await requireStoppedVM(of: volume, to: "restored", on: db)
            // Taking the row lock orders this against the snapshot's deletion.
            guard try await snapshot.lockAndRefresh(on: db), snapshot.desiredStatus == .present,
                snapshot.isPresentOnAgent
            else {
                throw Abort(.conflict, reason: "Only an available snapshot can be restored")
            }
            // A copy that starts while the data is being replaced would hold a
            // mix of old and restored data.
            let capturing = try await VolumeSnapshot.query(on: db)
                .filter(\.$volume.$id == volumeID)
                .filter(\.$status == .creating)
                .filter(\.$desiredStatus == .present)
                .count()
            let cloning = try await Volume.query(on: db)
                .filter(\.$sourceVolume.$id == volumeID)
                .filter(\.$status == .creating)
                .filter(\.$desiredStatus == .present)
                .count()
            guard capturing == 0, cloning == 0 else {
                throw Abort(
                    .conflict,
                    reason: "A snapshot or clone of this volume is still being made; restore it after that")
            }
            // Full-VM checkpoints live inside the qcow2 files that a local
            // restore replaces.
            if isLocal, let vmID = volume.$vm.id {
                guard try await VMSnapshot.query(on: db).filter(\.$vm.$id == vmID).count() == 0 else {
                    throw Abort(
                        .conflict,
                        reason: "The volume holds checkpoints of its VM, which a restore would destroy; "
                            + "delete the checkpoints or detach the volume first")
                }
            }
            volume.requestRestore(snapshotID: snapshotID)
        }

        req.logger.info(
            "Volume restore accepted",
            metadata: [
                "volumeId": .string(volumeID.uuidString),
                "snapshotId": .string(snapshotID.uuidString),
            ])
        return try await AcceptedMutation(
            VolumeService.response(for: volume, on: req.db), accepted
        ).acceptedResponse()
    }

    // MARK: - Export Snapshot

    /// Copy a snapshot to object storage
    /// POST /api/volumes/:volumeId/snapshots/:snapshotId/export
    ///
    /// The copy lets a volume be created from the snapshot in any pool and site,
    /// also when its own storage is lost. In a Ceph pool it holds only what
    /// changed since the volume's last exported snapshot. It is deleted with the
    /// snapshot.
    ///
    /// The permission is asked on the volume, as for a restore: the copy is
    /// charged to its project and leaves its host.
    @Sendable
    func exportSnapshot(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let volume = try await fetchVolumeWithAction(req: req, action: "volume:export")
        let snapshot = try await fetchSnapshot(req: req, of: volume)
        let snapshotID = try snapshot.requireID()

        let isCeph = try await VolumeService.pool(of: volume, on: req.db)?.mode == .ceph
        let previousAgentID = snapshot.agentId
        // Any client of the Ceph pool can read the snapshot. A local one is
        // where it was taken.
        let agentID = isCeph ? try await reachableAgentHolding(volume, req: req) : previousAgentID
        guard let agentID,
            await SnapshotArtifactMutation.agentConvergesSnapshots(agentID, app: req.application)
        else {
            throw Abort(.conflict, reason: "No agent that can read the snapshot is online")
        }
        guard
            try await VolumeService.agent(
                agentID, offers: AgentProtocolCompatibility.volumeSnapshotExport, on: req.db)
        else {
            throw Abort(
                .conflict, reason: "The snapshot's agent cannot export snapshots yet; update the agent first")
        }

        let project = try await volume.project(on: req.db)
        let accepted = try await req.resourceMutation.accept(
            .snapshotExport, on: snapshot, actor: actor, dispatch: .stateSync,
            on: req.db, app: req.application
        ) { @Sendable db in
            guard snapshot.desiredStatus == .present, snapshot.isPresentOnAgent else {
                throw Abort(.conflict, reason: "Only an available snapshot can be exported")
            }
            snapshot.agentId = agentID
            try await VolumeSnapshotExportService.request(snapshot, in: project, incremental: isCeph, on: db)
        }
        if let previousAgentID, previousAgentID != agentID {
            await req.application.agentService.ringDesiredStateDoorbell(agentId: previousAgentID)
        }

        req.logger.info(
            "Volume snapshot export accepted",
            metadata: [
                "snapshotId": .string(snapshotID.uuidString),
                "agentId": .string(agentID),
            ])
        return try AcceptedMutation(SnapshotResponse(from: snapshot), accepted).acceptedResponse()
    }

    // MARK: - Helper Methods

    private static let snapshotNotExported = Abort(
        .conflict, reason: "The snapshot has no complete export yet; export it first")

    /// The exported snapshot that a new volume of this project is made from.
    /// That copies the source volume's data, so it takes the same permission as
    /// a clone.
    private func exportedSnapshot(
        _ snapshotID: UUID, in projectID: UUID, req: Request
    ) async throws -> VolumeSnapshot {
        guard let snapshot = try await VolumeSnapshot.find(snapshotID, on: req.db),
            snapshot.$project.id == projectID
        else {
            throw Abort(.notFound, reason: "Source snapshot not found in this project")
        }
        try await req.authorize(
            "volume:clone", on: IAMNode(type: .volume, id: snapshot.$volume.id),
            "You don't have permission to clone the snapshot's volume")
        guard snapshot.exportedAt != nil else { throw Self.snapshotNotExported }
        return snapshot
    }

    /// The agents that a new volume of this project may be placed on.
    private static func eligibleAgents(
        for projectID: UUID, fromExport: Bool, on db: any Database, app: Application
    ) async throws -> [Agent] {
        let agents = try await app.agentService.getAgentList().serving(projectID: projectID, on: db)
        guard fromExport else { return agents }
        let capable = try await VolumeService.agents(
            offering: AgentProtocolCompatibility.volumeSnapshotExport, on: db)
        return agents.filter { $0.id.map(capable.contains) ?? false }
    }

    /// The snapshot in the path, which must be one of this volume's.
    private func fetchSnapshot(req: Request, of volume: Volume) async throws -> VolumeSnapshot {
        guard let snapshotID = req.parameters.get("snapshotId").flatMap(UUID.init(uuidString:)) else {
            throw Abort(.badRequest, reason: "Invalid snapshot ID")
        }
        guard
            let snapshot = try await VolumeSnapshot.query(on: req.db)
                .filter(\.$id == snapshotID)
                .filter(\.$volume.$id == volume.requireID())
                .first()
        else {
            throw Abort(.notFound, reason: "Snapshot not found")
        }
        return snapshot
    }

    /// Resolves the current executor and rings the former one when a Ceph
    /// client failover changes ownership. The new agent is included in the
    /// mutation's post-commit placement dispatch; the old sync removes this
    /// volume from its desired set immediately when it is still connected.
    private func reachableAgentHolding(_ volume: Volume, req: Request) async throws -> String? {
        let resolution = try await VolumeService.resolveAgentHolding(volume, on: req.db)
        if resolution.changed, let previous = resolution.previousAgentID {
            await req.application.agentService.ringDesiredStateDoorbell(agentId: previous)
        }
        return resolution.agentID
    }

    /// Fetch a volume and check permission, mirroring
    /// `fetchVMWithAction`/`fetchSandboxWithAction`.
    private func fetchVolumeWithAction(req: Request, action: String) async throws -> Volume {
        let volumeId = try req.requireUUIDParameter("volumeId", reason: "Invalid volume ID")

        return try await req.authorizedVolume(volumeId, action: action)
    }
}
