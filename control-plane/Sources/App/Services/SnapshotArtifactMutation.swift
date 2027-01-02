import Fluent
import Foundation
import StratoShared
import Vapor

/// Lifecycle mutations shared by all three snapshot-artifact families. Applies
/// desired state, records and dispatches through `ResourceMutation`, then lets
/// the agent's report close the loop.
enum SnapshotArtifactMutation {

    /// Appends the capture's attribution event and completes its idempotency
    /// reservation. Call inside the same transaction as the insert, after it:
    /// a mutation must never apply unrecorded, nor be recorded without applying.
    ///
    /// Separate from `ResourceMutation.accept` for the reason every create path
    /// is: the insert owns its transaction (each family's carries different
    /// quota and IAM work), so what is shared is completion and dispatch, not
    /// the transaction. Each caller reserves the key at the start of its own
    /// transaction before quota, uniqueness, or resource effects can run.
    static func recordCapture<A: SnapshotArtifactResource>(
        _ artifact: A,
        actor: MutationActor,
        idempotencyContext: IdempotencyRequestContext? = nil,
        on db: any Database
    ) async throws -> ResourceMutation.Accepted {
        let artifactID = try artifact.requireID()
        let event = try await ResourceEvent.record(
            .create,
            resourceKind: A.operationResourceKind,
            resourceID: artifactID,
            actor: actor,
            on: db)
        let accepted = ResourceMutation.Accepted(
            mutationID: try event.requireID(), targetGeneration: artifact.generation)
        try await IdempotencyService.complete(
            idempotencyContext,
            actor: actor,
            resourceKind: A.operationResourceKind,
            resourceID: artifactID,
            accepted: accepted,
            on: db)
        return accepted
    }

    /// Nudges the agent that should capture the artifact. Runs after the insert
    /// commits, so the sync it triggers can see the row.
    static func dispatchCapture<A: SnapshotArtifactResource>(
        _ artifact: A, app: Application
    ) throws {
        app.resourceMutation.dispatch(
            .create,
            resourceType: A.self,
            resourceID: try artifact.requireID(),
            targetGeneration: artifact.generation,
            agentIDs: artifact.agentId.map { [$0] } ?? [],
            strategy: .stateSync,
            app: app)
    }

    /// Accepts a delete: desired `.absent`, the finalizers its teardown owes,
    /// and the attribution event, in one transaction.
    ///
    /// The row outlives this call and is removed only after the owning agent's
    /// observed report stops listing it, making deletion durable across a
    /// control-plane restart.
    ///
    /// A person may ask again, to nudge a host that lost the first request. A
    /// sweep passes `refusingRepeats`, since every replica runs it.
    @discardableResult
    static func delete<A: SnapshotArtifactResource>(
        _ artifact: A,
        actor: MutationActor,
        idempotencyContext: IdempotencyRequestContext? = nil,
        idempotencyResponseBody:
            @escaping @Sendable (A, ResourceMutation.Accepted, any Database) async throws -> Data? = {
                _, _, _ in nil
            },
        reassignedAgentId: String? = nil,
        on db: any Database,
        app: Application,
        failureReason: String? = nil,
        refusingRepeats: Bool = false
    ) async throws -> ResourceMutation.Accepted {
        let artifactID = try artifact.requireID()

        var effectiveReassignedAgentId = reassignedAgentId
        if effectiveReassignedAgentId == nil,
            let volumeSnapshot = artifact as? VolumeSnapshot,
            let volume = try await Volume.find(volumeSnapshot.$volume.id, on: db),
            try await VolumeService.pool(of: volume, on: db)?.mode == .ceph
        {
            let resolution = try await VolumeService.resolveAgentHolding(volume, on: db)
            guard let selected = resolution.agentID else {
                throw Abort(
                    .conflict,
                    reason: "No configured Ceph client is online to delete this snapshot")
            }
            effectiveReassignedAgentId = selected
            if resolution.changed, let previous = resolution.previousAgentID {
                await app.agentService.ringDesiredStateDoorbell(agentId: previous)
            }
        }

        // An unplaced artifact or one whose agent is unavailable cannot confirm
        // teardown, so clear the agent finalizer rather than make it undeletable.
        let finalReassignedAgentId = effectiveReassignedAgentId
        let effectiveAgentId = finalReassignedAgentId ?? artifact.agentId
        let agentCanConverge = await agentConvergesSnapshots(effectiveAgentId, app: app)
        // A disconnected agent may still have a running push. Its journal,
        // not loss of the connection, determines when staging can be removed.
        let needsBackupReceipt = (artifact as? VolumeSnapshot)?.liveBackupVMID != nil
        let strategy: ResourceMutation.Dispatch =
            agentCanConverge || needsBackupReceipt
            ? .stateSync
            : .directResolution { @Sendable db in
                if artifact.agentId != nil {
                    app.logger.warning(
                        "Deleting snapshot record without agent teardown; its agent cannot converge snapshots",
                        metadata: [
                            "resourceKind": .string(A.operationResourceKind.rawValue),
                            "resourceId": .string(artifactID.uuidString),
                        ])
                }
                let outcome: ResourceFinalizerService.ClearOutcome
                do {
                    outcome = try await ResourceFinalizerService.clear(
                        .agentAbsent, from: artifact, on: db, app: app)
                } catch {
                    throw ResourceMutation.WorkError(
                        "Failed to delete snapshot record: \(error.localizedDescription)")
                }
                _ = outcome.isRemoved
            }

        let previousArtifactAgentId = artifact.agentId
        let accepted = try await ResourceMutation(
            agentDispatch: app.agentService,
            logger: app.logger,
            idempotencyContext: idempotencyContext
        ).accept(
            .delete,
            on: artifact,
            actor: actor,
            dispatch: strategy,
            on: db,
            app: app,
            beforeResourceLock: { @Sendable transaction in
                guard A.artifactKind == .sandboxSnapshot else { return }
                try await AdvisoryLock.acquireTransactionLock(
                    .object(.sandboxSnapshotLineage, id: artifactID), on: transaction)
                if let blocker = try await SnapshotDeletionGuard.blocker(
                    for: artifact, on: transaction)
                {
                    throw Abort(.conflict, reason: blocker)
                }
            },
            idempotencyResponseBody: idempotencyResponseBody,
            applying: { @Sendable transaction in
                // Another replica's sweep may have deleted it since the read.
                if refusingRepeats, artifact.isTerminating {
                    throw Abort(.conflict, reason: "This snapshot is already being deleted")
                }
                // Read under the row lock that accepting a restore takes too, so
                // of a restore and a delete at the same time only one succeeds.
                if A.artifactKind != .sandboxSnapshot,
                    let blocker = try await SnapshotDeletionGuard.blocker(for: artifact, on: transaction)
                {
                    throw Abort(.conflict, reason: blocker)
                }
                if let failureReason {
                    artifact.lastError = failureReason
                }
                // Stamp before the mark: `stampForDeletion` reads whether the
                // artifact is already terminating, and re-stamping a second DELETE
                // would resurrect tokens their participants have already cleared.
                try await ResourceFinalizerService.stampForDeletion(artifact, on: transaction)
                if let finalReassignedAgentId {
                    // Shared storage can move lifecycle execution without moving
                    // bytes. Persist the move under the artifact row lock.
                    artifact.agentId = finalReassignedAgentId
                }
                artifact.setDesiredStatus(.absent)
            }
        )
        if let previousArtifactAgentId, let finalReassignedAgentId,
            previousArtifactAgentId != finalReassignedAgentId
        {
            await app.agentService.ringDesiredStateDoorbell(agentId: previousArtifactAgentId)
        }
        return accepted
    }

    /// Accepts an export request: the placement fact "this snapshot should also
    /// exist in the control plane's object store".
    ///
    /// Sticky, and generation-bumping. Sticky because exporting again is the
    /// same desire restated, not a new one; generation-bumping because the agent's staleness guard drops any entry
    /// not newer than the last one it applied, so an export requested without a
    /// bump would be silently ignored.
    ///
    /// A previous completion stands. The artifacts are immutable once `.ready`,
    /// so a complete copy needs no second upload, and the transfer route takes
    /// none (#1945): the agent has nothing to do and the request converges.
    ///
    /// Pass the plain database, not a transaction: `accept` wakes the agent
    /// when its own transaction returns, and inside an outer one the agent
    /// would fetch its desired state before this change is committed.
    @discardableResult
    static func requestExport(
        _ snapshot: SandboxSnapshot,
        actor: MutationActor,
        idempotencyContext: IdempotencyRequestContext? = nil,
        on db: any Database,
        app: Application
    ) async throws -> ResourceMutation.Accepted {
        let snapshotID = try snapshot.requireID()
        return try await ResourceMutation(
            agentDispatch: app.agentService,
            logger: app.logger,
            idempotencyContext: idempotencyContext
        ).accept(
            .snapshotExport, on: snapshot, actor: actor, dispatch: .stateSync, on: db, app: app,
            beforeResourceLock: { @Sendable transaction in
                try await SandboxController.lockSnapshotLineage([snapshotID], on: transaction)
            },
            idempotencyResponseBody: { _, _, _ in nil },
            applying: { @Sendable transaction in
                guard let current = try await SandboxSnapshot.find(snapshotID, on: transaction), current.isReady
                else {
                    throw Abort(.conflict, reason: "Snapshot is no longer exportable")
                }
                // The exported copy is a second copy of the same bytes and
                // draws its own storage from the project's pool (issue #428).
                // Reserve it here, in the mutation's transaction, so a doomed
                // export is rejected before it occupies an agent. Skip it when
                // a complete copy already exists, since exporting again adds
                // nothing.
                if !current.isExported {
                    let project = try await current.project(on: transaction)
                    try await QuotaEnforcementService.reserveSnapshotStorage(
                        for: project, environment: current.environment,
                        size: current.exportSize ?? current.size ?? 0, on: transaction)
                }
                snapshot.exportDesired = true
            })
    }

    /// Whether `agentId` names an agent that can converge snapshot artifacts:
    /// known and online.
    ///
    /// Read on both the admission and the delete path, for opposite purposes —
    /// admission refuses so nothing is accepted that can never converge, and
    /// delete force-clears so nothing becomes undeletable.
    static func agentConvergesSnapshots(_ agentId: String?, app: Application) async -> Bool {
        guard let agentId, let info = await app.agentService.getAgentInfo(agentId) else { return false }
        return info.status == .online
    }

    /// Preflights capture admission on the agent that would hold the artifact,
    /// translating a refusal into the `409` the API contract uses for "this
    /// cannot be done right now".
    ///
    /// The capability proves a backend that can realize the capture is usable
    /// on that host (the `sandboxCapable` rule from issue #415); without it the
    /// request could only fail as a `degraded` condition long after admission.
    static func requireCaptureCapableAgent(
        _ agentId: String, kind: SnapshotArtifactKind, app: Application
    ) async throws {
        guard let info = await app.agentService.getAgentInfo(agentId) else {
            throw Abort(.conflict, reason: "Agent '\(agentId)' not found")
        }
        guard info.status == .online else {
            throw Abort(.conflict, reason: "Agent '\(agentId)' is offline")
        }
        let instant = try await ClusterClock.read(on: app.db)
        guard info.supportsSnapshotArtifact(kind, at: instant) else {
            throw Abort(
                .conflict,
                reason: "Agent '\(agentId)' cannot capture \(kind.protocolValue) artifacts "
                    + "(the required snapshot backend is unavailable); "
                    + "place the workload on a host with a capable backend.")
        }
    }
}

/// Why a snapshot artifact cannot be deleted right now, or nil to let it
/// through.
///
/// Shared by the API delete handlers and the retention sweep so an artifact
/// needed by a fork or an in-flight restore is refused identically whether
/// a human or the retention sweep asked.
enum SnapshotDeletionGuard {
    static func blocker<A: SnapshotArtifactResource>(
        for artifact: A, on db: any Database
    ) async throws -> String? {
        guard let snapshotID = artifact.id else { return nil }
        switch A.artifactKind {
        case .sandboxSnapshot:
            guard try await SandboxController.liveForkCount(from: snapshotID, on: db) == 0 else {
                return "Snapshot cannot be deleted while sandboxes forked from it still exist"
            }
            if let sandbox = try await Sandbox.find(artifact.parentID, on: db),
                sandbox.restoreSnapshotID == snapshotID, sandbox.desiredStatus != .absent,
                try await restorePending(on: sandbox, db: db)
            {
                return "Snapshot cannot be deleted while its sandbox is being restored from it"
            }
        case .vmCheckpoint:
            if let vm = try await VM.find(artifact.parentID, on: db),
                vm.restoreSnapshotID == snapshotID, vm.desiredStatus != .absent,
                try await restorePending(on: vm, db: db)
            {
                return "Checkpoint cannot be deleted while its VM is being restored from it"
            }
        case .volumeSnapshot:
            let restoring = try await Volume.query(on: db)
                .filter(\.$restoreSnapshotID == snapshotID)
                .filter(\.$desiredStatus == .present)
                .count()
            guard restoring == 0 else {
                return "Snapshot cannot be deleted while its volume is being restored from it"
            }
        default:
            break
        }
        return nil
    }

    // The snapshot ID persists after completion. A later unrelated mutation
    // must not pin an already consumed checkpoint again.
    static func restorePending<R: ConvergingResource>(on resource: R, db: any Database) async throws -> Bool {
        guard resource.observedGeneration < resource.generation else { return false }
        let id = try resource.requireID()
        let restore = try await ResourceEvent.query(on: db)
            .filter(\.$resourceKind == R.operationResourceKind)
            .filter(\.$resourceID == id)
            .filter(\.$phase == .requested)
            .filter(\.$mutation == .restore)
            .sort(\.$createdAt, .descending)
            .first()
        return resource.observedGeneration < (restore?.targetGeneration ?? resource.generation)
    }
}
