import Fluent
import Foundation
import StratoShared
import Vapor

/// Admission for the destructive, full-list side of observed-state ingestion.
/// Agent-supplied completeness is necessary but cannot authorize mass loss.
struct ObservedInventoryGuard {
    enum Section: String, Hashable, Sendable {
        case workloads, volumes, snapshots
    }

    struct Counts: Sendable {
        var placed = 0
        var destructiveAbsences = 0

        mutating func add<R: FinalizableResource>(
            _ established: [R], kind: WorkloadKind, reported: Set<UUID>, confirmed: ConfirmedAbsences
        ) {
            for resource in established {
                guard let id = resource.id else { continue }
                let absent = !reported.contains(id)
                if absent, confirmed.cover(resource, id: id, kind: kind) { continue }
                placed += 1
                if absent { destructiveAbsences += 1 }
            }
        }
    }

    /// Deletions the agent vouched for (STR-386), by artifact. They answer a
    /// request this control plane made, so they are the expected end of a
    /// delete and not a loss: a confirmed row leaves both sides of the count,
    /// where it can neither trip the guard nor dilute an unexplained loss.
    struct ConfirmedAbsences {
        private struct Key: Hashable {
            let kind: WorkloadKind
            let id: UUID
        }
        private var generations: [Key: Int64] = [:]

        init(_ report: ObservedStateReport) throws {
            for absence in report.confirmedAbsences.values {
                let key = Key(kind: absence.kind, id: try UUID(protocolString: absence.workloadID))
                generations[key] = max(generations[key] ?? absence.generation, absence.generation)
            }
        }

        /// Only a row that is being deleted, and only at the generation it is
        /// at now. The agent's word never explains the loss of a live row.
        func cover<R: FinalizableResource>(_ resource: R, id: UUID, kind: WorkloadKind) -> Bool {
            resource.isTerminating && covers(id: id, kind: kind, generation: resource.generation)
        }

        func covers(id: UUID, kind: WorkloadKind, generation: Int64) -> Bool {
            generations[Key(kind: kind, id: id)].map { $0 >= generation } ?? false
        }
    }

    let minimumResources: Int
    let percentOfPlaced: Int
    let allowBulkLoss: Bool

    init(configuration: ControlPlaneConfiguration) {
        minimumResources = configuration.int(.observedInventoryMinimumResources)
        percentOfPlaced = configuration.int(.observedInventoryPercentOfPlaced)
        allowBulkLoss = configuration.bool(.observedInventoryAllowBulkLoss)
    }

    func refusal(counts: [Section: Counts], acceptedSections: Set<Section>) -> String? {
        guard !allowBulkLoss else { return nil }
        let destructive = counts.values.reduce(0) { $0 + $1.destructiveAbsences }
        let placed = counts.values.reduce(0) { $0 + $1.placed }
        guard destructive > 0 else { return nil }
        let unproven = counts.keys.filter {
            !acceptedSections.contains($0) && counts[$0]!.destructiveAbsences > 0
        }.map(\.rawValue).sorted()
        let cause: String
        if !unproven.isEmpty {
            cause = "first authoritative inventory after registration for \(unproven.joined(separator: ", "))"
        } else {
            // Healthy inventory in one section cannot corroborate another
            // section's losses. Retain the aggregate check for combined losses
            // that stay below the absolute floor in each individual section.
            let excessiveSections = counts.filter { exceedsLimits($0.value) }.keys.map(\.rawValue).sorted()
            let aggregateExceeded = exceedsLimits(Counts(placed: placed, destructiveAbsences: destructive))
            guard aggregateExceeded || !excessiveSections.isEmpty else { return nil }
            let scope = excessiveSections.isEmpty ? "aggregate inventory" : excessiveSections.joined(separator: ", ")
            cause = "more than \(minimumResources) resources and \(percentOfPlaced)% of placed resources in \(scope)"
        }
        return
            "Control-plane inventory guard refused \(destructive) destructive absences among \(placed) placed resources: "
            + cause + ". No workload or storage observations from this report were applied. "
            + "Restore the host inventory or verify the loss before temporarily setting OBSERVED_INVENTORY_ALLOW_BULK_LOSS=true."
    }

    private func exceedsLimits(_ counts: Counts) -> Bool {
        counts.destructiveAbsences > minimumResources
            && Double(counts.destructiveAbsences) / Double(max(1, counts.placed)) > Double(percentOfPlaced) / 100
    }

    /// The counts of a report that lists everything placed on its agent, or nil
    /// for any other. Without an absence nothing can be refused, however much is
    /// placed there, so the ordinary report needs no row for this.
    static func countsWithoutLoss(
        for report: ObservedStateReport, placed versions: InventoryVersions
    ) throws -> [Section: Counts]? {
        var reported: [WorkloadKind: Set<UUID>] = [
            .vm: Set(try report.vms.values.map { try UUID(protocolString: $0.vmID) }),
            .sandbox: Set(try report.sandboxes.values.map { try UUID(protocolString: $0.sandboxID) }),
        ]
        var counts: [Section: Counts] = [.workloads: Counts()]
        if report.hasVolumes {
            reported[.volume] = Set(try report.volumes.values.map { try UUID(protocolString: $0.volumeID) })
            counts[.volumes] = Counts()
        }
        if report.hasSnapshots {
            let ids = Set(try report.snapshots.values.map { try UUID(protocolString: $0.snapshotID) })
            for kind: WorkloadKind in [.volumeSnapshot, .vmCheckpoint, .sandboxSnapshot] { reported[kind] = ids }
            counts[.snapshots] = Counts()
        }
        let isComplete = versions.rows.keys.allSatisfy { reported[$0.kind]?.contains($0.id) ?? true }
        return isComplete ? counts : nil
    }

    /// Count only authoritative sections. Nil storage lists cannot establish a
    /// baseline, dilute the percentage, or imply deletion. Pending creates do
    /// not assert presence and therefore are not treated as lost resources, and
    /// neither are deletions the agent explicitly confirmed (STR-386).
    static func counts(for report: ObservedStateReport, on db: any Database) async throws -> [Section: Counts] {
        try report.validateProtocol()
        var normalized = report
        try normalized.normalizeProtocolValues()
        let report = normalized
        // A VM between two hosts may be on either, whatever its row says.
        let migrating = try await VMMigrationFreeze.forAgent(report.agentID, on: db)
        let vms = try await VM.query(on: db).filter(\.$hypervisorId == report.agentID).all()
            .filter { !migrating.covers($0) }
        let sandboxes = try await Sandbox.query(on: db).filter(\.$hypervisorId == report.agentID).all()
        let establishedVMs = vms.filter { $0.isTerminating || $0.status.assertsAgentPresence }
        let establishedSandboxes = sandboxes.filter {
            $0.isTerminating || ($0.observedGeneration > 0 && $0.status.assertsAgentPresence)
        }
        let vmIDs = Set(try report.vms.values.map { try UUID(protocolString: $0.vmID) })
        let sandboxIDs = Set(try report.sandboxes.values.map { try UUID(protocolString: $0.sandboxID) })
        let confirmed = try ConfirmedAbsences(report)
        var workloads = Counts()
        workloads.add(establishedVMs, kind: .vm, reported: vmIDs, confirmed: confirmed)
        workloads.add(establishedSandboxes, kind: .sandbox, reported: sandboxIDs, confirmed: confirmed)
        var counts: [Section: Counts] = [.workloads: workloads]
        if report.hasVolumes {
            let observations = report.volumes.values
            let ids = Set(try observations.map { try UUID(protocolString: $0.volumeID) })
            let volumes = try await VolumeService.volumes(onAgent: report.agentID, on: db)
                .filter { !migrating.covers($0) }
            let established = volumes.filter { $0.isTerminating || ($0.observedGeneration > 0 && $0.status != .error) }
            var section = Counts()
            section.add(established, kind: .volume, reported: ids, confirmed: confirmed)
            counts[.volumes] = section
        }
        if report.hasSnapshots {
            let observations = report.snapshots.values
            let ids = Set(try observations.map { try UUID(protocolString: $0.snapshotID) })
            var snapshots = Counts()
            func include<A: SnapshotArtifactResource>(_ artifacts: [A]) {
                let established = artifacts.filter {
                    $0.isTerminating || ($0.observedGeneration > 0 && $0.isPresentOnAgent)
                }
                snapshots.add(
                    established, kind: A.artifactKind.workloadKind, reported: ids, confirmed: confirmed)
            }
            // An agent deletes a volume's snapshots with it, which the volume's
            // own deletion asked for. Their rows stay present until the
            // volume's goes, so they would look like a loss here.
            let volumeSnapshots = try await VolumeSnapshot.placed(onAgent: report.agentID, on: db)
            let missingVolumes = Set(
                volumeSnapshots.filter { $0.id.map { !ids.contains($0) } ?? false }.map(\.$volume.id))
            let deletedVolumes =
                missingVolumes.isEmpty
                ? []
                : Set(
                    try await Volume.query(on: db).filter(\.$id ~~ Array(missingVolumes)).all()
                        .filter(\.isTerminating).compactMap(\.id))
            include(
                volumeSnapshots.filter {
                    $0.id.map(ids.contains) == true || !deletedVolumes.contains($0.$volume.id)
                })
            include(try await VMSnapshot.placed(onAgent: report.agentID, on: db))
            include(try await SandboxSnapshot.placed(onAgent: report.agentID, on: db))
            counts[.snapshots] = snapshots
        }
        return counts
    }
}

extension AgentService {
    /// Reset per connection. A replica restart also starts with no accepted
    /// baseline; losing coordination must never authorize deletion.
    func beginObservedInventorySession(
        for agentKey: String, sessionID: UUID = UUID(), expectation: InventorySessionExpectation? = nil
    ) async throws {
        try await inInventoryOrder(for: agentKey) {
            try await self.rotateObservedInventorySession(
                for: agentKey, sessionID: sessionID, expectation: expectation)
        }
    }

    private func rotateObservedInventorySession(
        for agentKey: String, sessionID: UUID, expectation: InventorySessionExpectation?
    ) async throws {
        guard let id = await agentId(forKey: agentKey), let agentID = UUID(uuidString: id) else {
            throw Abort(.notFound, reason: "Cannot register inventory session for an unknown agent")
        }
        let session = sessionID
        try await InventorySessionFence.withLock(agentID: agentID, on: app.db, logger: app.logger) { db in
            try await db.transaction { tx in
                if case .matches(let expected) = expectation,
                    try await InventorySessionFence.current(agentID: agentID, on: tx) != expected
                {
                    throw Abort(.conflict, reason: "Agent registration was superseded while in flight")
                }
                try await InventorySessionFence.replace(session, agentID: agentID, on: tx)
                try await ResourceAdmissionService.invalidateSession(agentID: agentID, on: tx)
            }
        }
        observedInventorySessions[agentKey] = session
        acceptedInventorySections.removeValue(forKey: agentKey)
    }

    func endObservedInventorySession(for agentKey: String) async {
        await enqueueInventoryOperation(for: agentKey) { _ in
            await self.revokeObservedInventorySession(for: agentKey)
        }.value
    }

    private func revokeObservedInventorySession(for agentKey: String) async {
        guard let session = observedInventorySessions[agentKey] else { return }
        do {
            _ = try await endQueuedInventorySession(session: session, for: agentKey, reason: .revoked)
        } catch {
            app.logger.error("Failed to revoke inventory session: \(error)")
        }
    }
}
