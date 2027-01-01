import Fluent
import StratoShared
import Vapor

/// The agent-facing seam a mutation depends on, so the accept path can be
/// exercised through its own interface with an in-memory fake instead of a live
/// agent connection. Production adapter: `AgentService` (conformance below);
/// test adapter: a fake that records sync signals.
protocol AgentDispatch: Sendable {
    /// Whether the resource's owning agent is online somewhere in the cluster.
    /// False for an unplaced resource (nil id) or an offline/unknown agent.
    func agentIsOnline(agentId: String) async -> Bool

    /// Signal that the agent's desired state changed by ringing the broadcast
    /// doorbell. Losing the signal is safe: the agent re-fetches
    /// unconditionally on its own interval regardless.
    ///
    /// `includingNetworkController` also signals the network controller of the
    /// agent's site. Its state covers the whole site, so only for changes that
    /// may alter topology.
    func syncDesiredState(agentId: String, includingNetworkController: Bool) async
}

extension AgentService: AgentDispatch {
    func agentIsOnline(agentId: String) async -> Bool {
        guard let agent = await getAgentInfo(agentId) else { return false }
        return agent.status == .online
    }

    func syncDesiredState(agentId: String, includingNetworkController: Bool) async {
        if includingNetworkController {
            await syncDesiredState(agentId: agentId)
        } else {
            await ringDesiredStateDoorbell(agentId: agentId)
        }
    }
}

extension OperationResourceKind {
    /// Whether the mutation can change what a site's network controller is sent:
    /// which networks, interfaces and security groups its site uses. Volumes and
    /// snapshots have none of these, and a running workload has the same ones as
    /// a stopped one.
    func mayChangeTopology(_ mutation: VMOperationKind) -> Bool {
        switch self {
        case .virtualMachine, .sandbox:
            switch mutation {
            case .create, .delete, .attach, .detach: true
            case .boot, .shutdown, .reboot, .pause, .resume, .resize, .snapshot, .snapshotDelete, .restore,
                .snapshotExport, .throttle, .run, .guestConfig:
                false
            }
        default: false
        }
    }
}

/// Accepts one asynchronous lifecycle mutation on a VM or sandbox and hands it
/// to the reconciliation loop (ADR 0001 stage 4, STR-147).
///
/// Applies the desired-state change, stamps how long convergence may take,
/// appends the attribution record, and reaches the agent. Completion is the
/// resource's own `observedGeneration >= generation` fact, not side-table state.
///
/// The client gets `202 { resource, targetGeneration, mutationId }` and polls
/// the resource's `conditions`, not an operation.
///
/// **The dropped mutex.** `ResourceOperation.begin` rejected a mutation while
/// another was pending, with `409`. Nothing here does, and that is deliberate:
/// desired state is level-triggered, so two overlapping writes leave the last
/// one standing and the agent converges on it — which is what a user pressing
/// "stop" during a slow start actually wants. A delete is the exception: once
/// it is accepted, only another delete is. The one place overlap was more
/// than a race in name is the resize path's quota delta, and that is guarded
/// where it belongs, by recomputing the delta inside the mutation transaction.
/// `Idempotency-Key` is a separate concern: it collapses two deliveries of one
/// caller intent while leaving two independently keyed intents free to overlap.
struct ResourceMutation {
    /// The agent seam. Injected so tests substitute a fake for the live actor.
    let agentDispatch: any AgentDispatch
    let logger: Logger
    let idempotencyContext: IdempotencyRequestContext?

    init(
        agentDispatch: any AgentDispatch,
        logger: Logger,
        idempotencyContext: IdempotencyRequestContext? = nil
    ) {
        self.agentDispatch = agentDispatch
        self.logger = logger
        self.idempotencyContext = idempotencyContext
    }

    /// How an accepted mutation reaches the agent after the transaction
    /// commits. The uniform scaffolding — background hand-off, drain guards,
    /// degrading the resource when the work fails — belongs here; only the
    /// reach-the-agent step differs.
    enum Dispatch {
        /// Desired state is written; nudge the owning agent. An unplaced or
        /// offline resource is degraded now rather than left to sit until its
        /// deadline, exactly as the operation path failed it now.
        case stateSync
        /// Background work that reaches an agent (create: schedule, place,
        /// first sync). Degrades the resource on throw; success is left to the
        /// agent's observed report.
        case placement(@Sendable (any Database) async throws -> Void)
        /// Resolve locally with no agent teardown (the offline/unplaced
        /// delete): run the removal work. The resource's finalizers remain the
        /// source of truth when cleanup is still outstanding.
        case directResolution(@Sendable (any Database) async throws -> Void)
    }

    /// Metadata may advance generation during planning. The accepted deadline
    /// identifies this unplaced VM attempt; failure locks and settles its current
    /// generation without touching a later retry, deletion or committed placement.
    struct PlacementFailure: LocalizedError {
        let deadline: Date
        let reason: String
        var errorDescription: String? { reason }
    }

    /// What the `202` needs: the generation the client waits for, and the id of
    /// the `resource_events` row that recorded the request.
    ///
    /// The id is the delete path's completion signal. Every other mutation is
    /// answerable from the resource itself, but a delete succeeds by the
    /// resource ceasing to exist, and a polling client's `404` means deleted,
    /// never-existed and not-authorized alike. `GET /api/operations/{id}`
    /// answers for this id after the row is gone.
    struct Accepted: Sendable {
        let mutationID: UUID
        let targetGeneration: Int64
        /// The response captured before dispatch can change or remove the resource.
        let responseBody: Data?

        init(mutationID: UUID, targetGeneration: Int64, responseBody: Data? = nil) {
            self.mutationID = mutationID
            self.targetGeneration = targetGeneration
            self.responseBody = responseBody
        }

        func committedResponse() throws -> Response {
            guard let response = cachedResponse() else {
                throw Abort(.internalServerError, reason: "Missing committed mutation response")
            }
            return response
        }

        func cachedResponse() -> Response? {
            guard let responseBody else { return nil }
            var headers = HTTPHeaders()
            headers.contentType = .json
            return Response(status: .accepted, headers: headers, body: .init(data: responseBody))
        }
    }

    /// Wraps a dispatch-work failure with a locating prefix so it reads well as
    /// the resource's `conditions.degraded.reason`.
    struct WorkError: Error, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Applies `mutation` to `resource`, records it, and dispatches.
    ///
    /// One transaction covers the desired-state change, the convergence
    /// deadline, and the attribution event, so a mutation can never apply
    /// unrecorded (nor be recorded without applying). `mutation` need not save
    /// the resource — this saves it once afterwards, which is also what
    /// persists the deadline.
    ///
    /// The transaction opens by locking the row and refreshing the columns the
    /// reconciliation loop owns (`lockAndRefresh`). That is what replaces the
    /// dropped `409` — not by refusing the second mutation, but by serializing
    /// it: the caller's instance was loaded before the request and its `save`
    /// writes the whole row, so without the refresh a racing mutation's
    /// generation bump would be lost and a concurrent observed-state report's
    /// `observedGeneration` would be written *backwards*.
    ///
    @discardableResult
    func accept<R: FinalizableResource>(
        _ kind: VMOperationKind,
        on resource: R,
        actor: MutationActor,
        dispatch strategy: Dispatch,
        on db: any Database,
        app: Application,
        applying mutation: @escaping @Sendable (any Database) async throws -> Void = { _ in }
    ) async throws -> Accepted {
        try await accept(
            kind, on: resource, actor: actor, dispatch: strategy, on: db, app: app,
            beforeResourceLock: { _ in },
            idempotencyResponseBody: { _, _, _ in nil },
            applying: mutation)
    }

    /// Variant for responses that must be retained before the resource can be
    /// removed, notably deletes. Requiring the label keeps ordinary trailing
    /// mutation closures source-compatible with the original overload.
    @discardableResult
    func accept<R: FinalizableResource>(
        _ kind: VMOperationKind,
        on resource: R,
        actor: MutationActor,
        dispatch strategy: Dispatch,
        on db: any Database,
        app: Application,
        captureResponseWithoutKey: Bool = false,
        idempotencyResponseBody:
            @escaping @Sendable (R, Accepted, any Database) async throws -> Data?,
        applying mutation: @escaping @Sendable (any Database) async throws -> Void
    ) async throws -> Accepted {
        try await accept(
            kind, on: resource, actor: actor, dispatch: strategy, on: db, app: app,
            beforeResourceLock: { _ in },
            captureResponseWithoutKey: captureResponseWithoutKey,
            idempotencyResponseBody: idempotencyResponseBody,
            applying: mutation)
    }

    /// The narrow escape hatch for a cross-row invariant whose advisory lock
    /// must precede the resource row lock. `beforeResourceLock` runs as the
    /// first statement in the same transaction. Both closures are required and
    /// labeled so an ordinary trailing mutation closure cannot bind here.
    @discardableResult
    func accept<R: FinalizableResource>(
        _ kind: VMOperationKind,
        on resource: R,
        actor: MutationActor,
        dispatch strategy: Dispatch,
        on db: any Database,
        app: Application,
        beforeResourceLock: @escaping @Sendable (any Database) async throws -> Void,
        captureResponseWithoutKey: Bool = false,
        idempotencyResponseBody:
            @escaping @Sendable (R, Accepted, any Database) async throws -> Data?,
        applying mutation: @escaping @Sendable (any Database) async throws -> Void
    ) async throws -> Accepted {
        // The agent is woken when the transaction below returns. Inside an outer
        // one it would fetch its desired state before anything is committed.
        assert(!db.inTransaction, "accept opens its own transaction and must not run inside another")
        let resourceID = try resource.requireID()
        let (accepted, placementAgentIDs) = try await db.transaction { db in
            try await IdempotencyService.reserve(idempotencyContext, actor: actor, on: db)
            if let artifact = resource as? any SnapshotArtifactResource {
                try await artifact.keepParent(on: db)
            }
            try await beforeResourceLock(db)
            guard try await resource.lockAndRefresh(on: db) else {
                throw Abort(
                    .notFound,
                    reason: "This \(R.operationResourceKind.displayName) no longer exists")
            }
            // Under the lock, so a delete that landed a moment ago counts. A
            // delete has already set other rows to be removed, a VM's boot
            // volume first, so nothing may turn the resource back (STR-430).
            if kind != .delete { try resource.requireNotTerminating() }
            try await VMMigrationFreeze.requireSettled(resource, on: db)
            let expectedGeneration = resource.generation

            // Resolve the delivery/attribution scope before the mutation: the
            // organization lookup walks the hierarchy, and only the generation
            // moves under a mutation.
            var scope = try await ResourceEvent.scope(
                of: R.operationResourceKind, id: resourceID, on: db)

            try await mutation(db)
            switch try await resource.advanceDesiredStateGeneration(
                expectedGeneration: expectedGeneration, on: db)
            {
            case .applied:
                break
            case .missing:
                throw Abort(
                    .notFound,
                    reason: "This \(R.operationResourceKind.displayName) no longer exists")
            case .superseded(let actualGeneration):
                // `lockAndRefresh` holds this row through the transaction, so
                // this is an invariant violation rather than an ordinary race.
                throw Abort(
                    .internalServerError,
                    reason: "Desired-state generation advanced unexpectedly from "
                        + "\(expectedGeneration) to \(actualGeneration) while its row was locked")
            }
            // Start the convergence budget only after every admission and row
            // lock has completed. A lock wait must not consume the agent's
            // opportunity to realize the mutation after this transaction.
            let acceptedAt = try await ClusterClock.read(on: db)
            if actor.type != .system, let sandbox = resource as? Sandbox {
                SandboxActivityService.touch(sandbox, at: acceptedAt)
            }
            resource.extendConvergenceDeadline(
                by: R.operationResourceKind.completionBudgetSeconds(for: kind),
                from: acceptedAt)
            try await resource.save(on: db)
            if actor.type == .system, let sandbox = resource as? Sandbox {
                try await SandboxIdleFenceService.finalizePendingAdmission(sandbox, on: db)
            }
            if kind == .delete {
                try await ResourceFinalizerService.stampOrphanReapAge(for: resource, on: db)
            }

            scope.generation = resource.generation
            let event = try await ResourceEvent.record(
                kind,
                resourceKind: R.operationResourceKind,
                resourceID: resourceID,
                actor: actor,
                scope: scope,
                on: db)
            let acceptedIdentity = Accepted(
                mutationID: try event.requireID(), targetGeneration: resource.generation)
            let responseBody: Data?
            if idempotencyContext == nil && !captureResponseWithoutKey {
                responseBody = nil
            } else {
                responseBody = try await idempotencyResponseBody(resource, acceptedIdentity, db)
                if captureResponseWithoutKey && responseBody == nil {
                    throw Abort(.internalServerError, reason: "Missing mutation response before commit")
                }
            }
            let accepted = Accepted(
                mutationID: acceptedIdentity.mutationID,
                targetGeneration: acceptedIdentity.targetGeneration,
                responseBody: responseBody)
            try await IdempotencyService.complete(
                idempotencyContext,
                actor: actor,
                resourceKind: R.operationResourceKind,
                resourceID: resourceID,
                accepted: accepted,
                responseBody: responseBody,
                on: db)
            return (
                accepted,
                try await resource.placementAgentIDs(on: db)
            )
        }

        dispatch(
            kind, resourceType: R.self, resourceID: resourceID,
            targetGeneration: accepted.targetGeneration,
            agentIDs: placementAgentIDs, strategy: strategy, app: app)
        return accepted
    }

    /// Dispatches a mutation applied *outside* `accept` — the create paths,
    /// whose retrying IPAM transaction owns the whole insert. Same background
    /// hand-off and failure path, without the transaction.
    func dispatch<R: ConvergingResource>(
        _ kind: VMOperationKind,
        resourceType: R.Type,
        resourceID: UUID,
        targetGeneration: Int64,
        agentIDs: [String],
        strategy: Dispatch,
        app: Application
    ) {
        switch strategy {
        case .stateSync:
            app.backgroundTasks.spawn {
                guard !agentIDs.isEmpty else {
                    await degrade(
                        R.self, id: resourceID, mutation: kind,
                        expectedGeneration: targetGeneration,
                        reason: "This \(R.operationResourceKind.displayName) is not placed on any agent",
                        app: app)
                    return
                }
                for agentId in agentIDs {
                    guard await agentDispatch.agentIsOnline(agentId: agentId) else {
                        await degrade(
                            R.self, id: resourceID, mutation: kind,
                            expectedGeneration: targetGeneration,
                            reason: "Agent \(agentId) is offline; the "
                                + "\(R.operationResourceKind.displayName) cannot converge to the requested state",
                            app: app)
                        continue
                    }
                    await agentDispatch.syncDesiredState(
                        agentId: agentId,
                        includingNetworkController: R.operationResourceKind.mayChangeTopology(kind))
                }
            }

        case .placement(let work), .directResolution(let work):
            app.backgroundTasks.spawn {
                // Bail if shutdown's drain already cancelled us — background
                // work dereferences `app.db` immediately.
                guard let db = app.liveDB else { return }
                do {
                    _ = try await work(db)
                } catch {
                    if let failure = error as? PlacementFailure {
                        await degradeUnplacedVM(id: resourceID, mutation: kind, failure: failure, app: app)
                    } else {
                        await degrade(
                            R.self, id: resourceID, mutation: kind,
                            expectedGeneration: targetGeneration,
                            reason: error.localizedDescription, app: app)
                    }
                }
            }
        }
    }

    private func degradeUnplacedVM(
        id: UUID, mutation: VMOperationKind, failure: PlacementFailure, app: Application
    ) async {
        guard let db = app.liveDB else { return }
        do {
            try await db.measuredTransaction { tx in
                guard let vm = try await VM.find(id, on: tx),
                    try await vm.lockAndRefresh(on: tx), vm.hypervisorId == nil,
                    vm.desiredStatus != .absent,
                    vm.convergenceDeadline == failure.deadline
                else { return }
                let outcome = try await ResourceConvergence.recordFailure(
                    vm, mutation: mutation, reason: failure.reason,
                    telemetryReason: "mutation_failed", at: try await ClusterClock.read(on: tx), on: tx)
                if outcome == .recorded {
                    logger.warning(
                        "Unplaced VM placement failed",
                        metadata: [
                            "resourceId": .string(id.uuidString), "error": .string(failure.reason),
                        ])
                }
            }
        } catch {
            logger.error(
                "Failed to record an unplaced VM failure: \(error)",
                metadata: ["resourceId": .string(id.uuidString)])
        }
    }

    /// Records a convergence failure on the resource: the `degraded` half of
    /// its `conditions`, plus the resolution of whatever in-flight state the
    /// failed mutation left behind.
    ///
    /// Every effect is drain-safe: it bails before touching a torn-down
    /// `app.db`.
    private func degrade<R: ConvergingResource>(
        _ type: R.Type,
        id: UUID,
        mutation: VMOperationKind,
        expectedGeneration: Int64,
        reason: String,
        app: Application
    ) async {
        guard let db = app.liveDB else { return }
        do {
            guard let resource = try await R.find(id, on: db) else { return }
            // Judged under the row lock: a report can confirm the mutation
            // while its dispatch is failing, and a recorded failure is final.
            // Without a deadline, only an unconfirmed generation is unfinished.
            let outcome = try await db.measuredTransaction { tx -> ResourceConvergence.WriteOutcome in
                guard try await resource.lockAndRefresh(on: tx) else { return .missing }
                guard resource.generation == expectedGeneration else {
                    return .superseded(actualGeneration: resource.generation)
                }
                guard resource.convergenceDeadline != nil || resource.observedGeneration < expectedGeneration
                else { return .alreadyRecorded }
                return try await ResourceConvergence.recordFailure(
                    resource, mutation: mutation, reason: reason,
                    telemetryReason: "mutation_failed", at: try await ClusterClock.read(on: tx), on: tx)
            }
            if case .superseded(let actualGeneration) = outcome {
                Telemetry.desiredStateWriteConflict(
                    resourceKind: R.operationResourceKind.rawValue, writer: "mutation_failed")
                logger.warning(
                    "Dropped a mutation failure after newer desired state superseded it",
                    metadata: [
                        "resourceKind": .string(R.operationResourceKind.rawValue),
                        "resourceId": .string(id.uuidString),
                        "expectedGeneration": .stringConvertible(expectedGeneration),
                        "actualGeneration": .stringConvertible(actualGeneration),
                    ])
                return
            }
            guard outcome == .recorded else { return }
            logger.warning(
                "Resource mutation failed",
                metadata: [
                    "resourceKind": .string(R.operationResourceKind.rawValue),
                    "resourceId": .string(id.uuidString),
                    "mutation": .string(mutation.rawValue),
                    "error": .string(reason),
                ])
            // The intent was abandoned at a new generation. An offline agent
            // fetches it when it comes back.
            guard resource.generation != expectedGeneration else { return }
            for agentId in try await resource.placementAgentIDs(on: db)
            where await agentDispatch.agentIsOnline(agentId: agentId) {
                await agentDispatch.syncDesiredState(
                    agentId: agentId,
                    includingNetworkController: R.operationResourceKind.mayChangeTopology(mutation))
            }
        } catch {
            logger.error(
                "Failed to record a convergence failure: \(error)",
                metadata: ["resourceId": .string(id.uuidString)])
        }
    }
}

extension Application {
    /// Cheap to construct (it holds references), so it is materialized per
    /// access rather than stored — the same idiom as
    /// `resourceOperationCoordinator`.
    var resourceMutation: ResourceMutation {
        ResourceMutation(agentDispatch: agentService, logger: logger, idempotencyContext: nil)
    }
}

extension Request {
    var resourceMutation: ResourceMutation {
        ResourceMutation(
            agentDispatch: application.agentService,
            logger: logger,
            idempotencyContext: idempotencyContext)
    }
}

// MARK: - Convergence outcomes

/// The two writes that take a resource out of "converging": it got there, or
/// it will not.
///
/// Both are the transitions the operations façade, the completion webhooks, and
/// the frontend's refetch loop all read, so they live in one place rather than
/// once per caller — `ObservedStateApplier` (the agent's report), the
/// stuck-convergence sweep (the deadline), and `ResourceMutation` (dispatch
/// that never reached an agent).
enum ResourceConvergence {
    enum WriteOutcome: Equatable, Sendable {
        case recorded
        case alreadyRecorded
        case superseded(actualGeneration: Int64)
        case missing
    }

    enum FailureRecordingContext: Sendable {
        /// A direct dispatch failure, or any caller whose model still reflects
        /// the durable resource row.
        case resourceState
        /// The observed-state applier has already mirrored the agent's failure
        /// onto its in-memory model. The supplied generation and deadline state
        /// are what the row carried before that report. A live deadline means a
        /// previously reported blocked error is still an unfinished mutation,
        /// so a later terminal report must settle it rather than look duplicate.
        case observedReport(previousFailureGeneration: Int64?, hadActiveDeadline: Bool)
        /// The deadline sweep locked and refreshed this generation while its
        /// deadline remained expired. It must settle even when a blocked report
        /// already exposed the same generation as degraded.
        case expiredDeadline
    }

    /// Finalizes one model returned by the overdue-deadline query, if the same
    /// generation is still overdue after locking and refreshing its row.
    ///
    /// The refresh and verdict share one transaction. A successful agent
    /// report that commits first therefore clears the deadline and is observed
    /// here; a report that arrives later waits behind this lock and sees the
    /// terminal state. Splitting the deadline claim from `recordFailure` would
    /// leave a gap where a success could commit before this stale model was
    /// saved back over it.
    @discardableResult
    static func recordExpiredDeadline<R: ConvergingResource>(
        _ resource: R,
        mutation: VMOperationKind,
        at instant: ClusterInstant,
        timeoutReason: String,
        on db: any Database
    ) async throws -> WriteOutcome {
        let expectedGeneration = resource.generation
        return try await db.measuredTransaction { tx -> WriteOutcome in
            guard try await resource.lockAndRefresh(on: tx) else { return .missing }
            guard resource.generation == expectedGeneration else {
                return .superseded(actualGeneration: resource.generation)
            }
            guard let deadline = resource.convergenceDeadline, deadline <= instant.date else {
                return .alreadyRecorded
            }

            // Preserve the prior sweep behavior for a row that is already
            // converged when locked: close its stale deadline without emitting
            // a second convergence outcome.
            if resource.isConverged {
                resource.convergenceDeadline = nil
                try await resource.save(on: tx)
                return .alreadyRecorded
            }

            // The condition a client already sees, if there is one: it also
            // covers a control-plane assembly failure, which `lastError` doesn't.
            let degraded = resource.conditions.degraded
            let reason = degraded?.sinceGeneration == resource.generation ? degraded?.reason : nil
            return try await recordFailure(
                resource, mutation: mutation, reason: reason ?? timeoutReason,
                telemetryReason: "stuck_convergence", context: .expiredDeadline,
                at: instant, on: tx)
        }
    }

    /// Marks a resource degraded for `reason` and resolves the in-flight state
    /// the failed mutation left, saving the row, appending the `failed` event
    /// of each request it settles, and enqueuing the `operation.failed` webhook
    /// **in one transaction**.
    ///
    /// The transaction is load-bearing, not hygiene. The save is what flips the
    /// `failedGeneration == generation` guard below, and the enqueue is what
    /// tells the user. Committing the first without the second would leave the
    /// guard permanently satisfied — no later report and no sweep pass would
    /// re-enter — so `resolveForStuckOperation` would never run, the
    /// unachieved intent would never be abandoned, and it would replay on every
    /// sync while the user was told nothing. Rolling both back instead costs a
    /// retry.
    ///
    /// The transaction composes with a caller transaction. Observed-state
    /// application already holds the resource row lock while re-evaluating a
    /// bulk-loaded report; dispatch failures and sweeps open the outermost one.
    /// In either case callers pass pending row changes on `resource` and let
    /// this persist them.
    ///
    /// Idempotent by the `failedGeneration == generation` guard: a caller
    /// repeating an already-recorded failure — the agent restating the same
    /// error on every heartbeat — does nothing. Returns whether this call
    /// recorded it.
    ///
    /// `context` distinguishes the three views callers can hold. The observed
    /// applier supplies the failure generation and deadline state from before
    /// it mirrored the report, so that mirror cannot suppress the first
    /// terminal verdict or a terminal verdict that follows a blocked report at
    /// the same generation. A deadline sweep deliberately bypasses the
    /// failure-pair guard after it locks and rechecks the expired deadline: a
    /// blocked report exposes the remedy before the deadline but is not a
    /// terminal verdict, and the sweep must still resolve intent and enqueue
    /// the failure webhook. Direct callers read the model as usual.
    ///
    /// Note that the resolution *bumps the generation*: abandoning an
    /// unachieved intent is itself a desired-state change
    /// (`revertDesiredToObserved`), so `failedGeneration` ends one behind
    /// `generation`. That is the shape `ResourceConditions` documents — a
    /// failure that stands against a newer target — and it is why the
    /// stuck-convergence sweep locks and rechecks the deadline rather than
    /// relying on this guard to stay true across passes.
    @discardableResult
    static func recordFailure<R: ConvergingResource>(
        _ resource: R,
        mutation: VMOperationKind,
        reason: String,
        telemetryReason: String,
        context: FailureRecordingContext = .resourceState,
        at instant: ClusterInstant,
        on db: any Database
    ) async throws -> WriteOutcome {
        let expectedGeneration = resource.generation
        let recorded: Int64?
        switch context {
        case .resourceState:
            recorded = resource.failedGeneration
        case .observedReport(let previousFailureGeneration, let hadActiveDeadline):
            recorded = hadActiveDeadline ? nil : previousFailureGeneration
        case .expiredDeadline:
            recorded = nil
        }
        if recorded == expectedGeneration {
            let outcome = try await db.transaction { tx -> WriteOutcome in
                switch try await DesiredStateGenerationWriter.lockCurrent(
                    schema: R.schema,
                    id: try resource.requireID(),
                    expectedGeneration: expectedGeneration,
                    on: tx)
                {
                case .applied:
                    return .alreadyRecorded
                case .missing:
                    return .missing
                case .superseded(let actualGeneration):
                    return .superseded(actualGeneration: actualGeneration)
                }
            }
            if case .superseded = outcome {
                Telemetry.desiredStateWriteConflict(
                    resourceKind: R.operationResourceKind.rawValue, writer: telemetryReason)
            }
            return outcome
        }

        // As in `recordSuccess`: a live deadline is what says a mutation was
        // outstanding. Without one, the requests at this generation have had
        // their verdict, and a later failure is not theirs.
        let wasOutstanding = resource.convergenceDeadline != nil
        let failurePairChanged =
            resource.lastError != reason || resource.failedGeneration != resource.generation
        resource.convergencePhase = nil
        resource.lastError = reason
        resource.failedGeneration = expectedGeneration
        if let timestamped = resource as? any TimestampedConvergenceObservable {
            // The observed-state path timestamps before it enters this shared
            // mutation verdict. Preserve that first-observed instant; direct
            // dispatch and sweep failures still need a timestamp of their own.
            if failurePairChanged || timestamped.lastErrorAt == nil {
                timestamped.lastErrorAt = instant.date
            }
        }
        resource.convergenceDeadline = nil
        let wasInError = resource.isInError
        let desiredStateChanged = resource.resolveForStuckOperation(mutation: mutation, at: instant)

        let (outcome, request) = try await db.transaction { tx -> (WriteOutcome, ResourceEvent?) in
            switch try await DesiredStateGenerationWriter.lockCurrent(
                schema: R.schema,
                id: try resource.requireID(),
                expectedGeneration: expectedGeneration,
                on: tx)
            {
            case .missing:
                return (.missing, nil)
            case .superseded(let actualGeneration):
                return (.superseded(actualGeneration: actualGeneration), nil)
            case .applied:
                break
            }

            if desiredStateChanged {
                switch try await resource.advanceDesiredStateGeneration(
                    expectedGeneration: expectedGeneration, on: tx)
                {
                case .applied:
                    break
                case .missing:
                    return (.missing, nil)
                case .superseded(let actualGeneration):
                    return (.superseded(actualGeneration: actualGeneration), nil)
                }
            }
            try await resource.save(on: tx)
            if wasOutstanding {
                try await ResourceEvent.recordFailures(
                    of: resource, at: expectedGeneration, reason: reason, on: tx)
            }
            if let vm = resource as? VM {
                try await VMGuestConfigMutation.recordOperationFailure(for: vm, at: expectedGeneration, on: tx)
            }
            let request = try await WebhookEvents.enqueueMutationOutcome(
                for: resource, succeeded: false, error: reason, on: tx)
            return (.recorded, request)
        }
        if case .recorded = outcome, !wasInError, resource.isInError {
            Telemetry.workloadEnteredError(R.operationResourceKind, reason: telemetryReason)
        }
        // Without an outstanding mutation, the latest request succeeded long ago
        // and this is a failure to keep what it asked for. A delete is not
        // settled by a failure either: it stays wanted, and the reap settles it
        // however long that takes.
        if wasOutstanding, let request, request.mutation != .delete, request.mutation != .snapshotDelete {
            Telemetry.mutationSettled(request, succeeded: false)
        }
        if case .superseded = outcome {
            Telemetry.desiredStateWriteConflict(
                resourceKind: R.operationResourceKind.rawValue, writer: telemetryReason)
        }
        return outcome
    }

    /// Persists a converged resource and enqueues `operation.completed`, in one
    /// transaction for the reason `recordFailure` opens one: clearing the
    /// deadline is what closes the transition, and committing that without the
    /// outbox row loses the completion permanently — the next report sees a
    /// resource that was already converged and never re-enters.
    ///
    /// A live deadline is what says a mutation was actually outstanding, and it
    /// gates the *webhook*, not the save. Without that gate, a resource that
    /// drifts into its desired state on its own — a guest powering itself off
    /// while desired is `shutdown` — would fire a completion naming whichever
    /// mutation happened to be the most recent, which is not what converged.
    static func recordSuccess<R: ConvergingResource>(
        _ resource: R, on db: any Database
    ) async throws -> WriteOutcome {
        let expectedGeneration = resource.generation
        let wasOutstanding = resource.convergenceDeadline != nil
        resource.convergenceDeadline = nil
        let (outcome, request) = try await db.transaction { tx -> (WriteOutcome, ResourceEvent?) in
            switch try await DesiredStateGenerationWriter.lockCurrent(
                schema: R.schema,
                id: try resource.requireID(),
                expectedGeneration: expectedGeneration,
                on: tx)
            {
            case .missing:
                return (.missing, nil)
            case .superseded(let actualGeneration):
                return (.superseded(actualGeneration: actualGeneration), nil)
            case .applied:
                break
            }
            try await resource.save(on: tx)
            guard wasOutstanding else { return (.alreadyRecorded, nil) }
            let request = try await WebhookEvents.enqueueMutationOutcome(
                for: resource, succeeded: true, error: nil, on: tx)
            return (.recorded, request)
        }
        if let request { Telemetry.mutationSettled(request, succeeded: true) }
        if case .superseded = outcome {
            Telemetry.desiredStateWriteConflict(
                resourceKind: R.operationResourceKind.rawValue, writer: "observed_success")
        }
        return outcome
    }
}

// MARK: - Response

/// The body of a `202` from a lifecycle mutation (ADR 0001 stage 4).
///
/// `resource` is the resource as the mutation left it, so a client has
/// something to render without a second round trip; `targetGeneration` is what
/// its `conditions.observedGeneration` has to reach; `mutationId` names the
/// `resource_events` row, which is what `GET /api/operations/{id}` answers for
/// once a deleted resource is gone.
struct AcceptedMutation<Resource: Content>: Content {
    let resource: Resource
    let targetGeneration: Int64
    let mutationId: UUID

    init(_ resource: Resource, _ accepted: ResourceMutation.Accepted) {
        self.resource = resource
        self.targetGeneration = accepted.targetGeneration
        self.mutationId = accepted.mutationID
    }

    /// `202 Accepted` carrying this body. Every converted VM and sandbox
    /// lifecycle endpoint answers with it.
    func acceptedResponse() throws -> Response {
        let response = Response(status: .accepted)
        try response.content.encode(self)
        return response
    }

    /// JSON bytes suitable for retaining with an idempotency claim inside the
    /// mutation transaction. Delete replay cannot depend on the resource row
    /// still existing when the caller retries.
    func encodedBody() throws -> Data {
        guard let data = try acceptedResponse().body.data else {
            throw Abort(.internalServerError, reason: "The accepted mutation response had no body")
        }
        return data
    }
}
