import Fluent
import Foundation
import StratoShared
import Vapor

extension ObservedStateApplier {
    struct MigrationOutcome: Sendable {
        /// The reporting agent should get a sync now.
        var changed = false
        var peers: Set<String> = []
    }

    /// Records how far each live migration has got on the reporting side, and
    /// moves the VM when its guest has arrived (STR-13, ADR 0015).
    func applyObservedMigrations(
        _ report: ObservedStateReport, at instant: ClusterInstant, on db: any Database
    ) async throws -> MigrationOutcome {
        guard let agentID = UUID(uuidString: report.agentID) else { return MigrationOutcome() }
        let open = try await VMMigration.involving(agentID: agentID, on: db).compactMap(\.id)
        guard !open.isEmpty else { return MigrationOutcome() }
        let observations = Dictionary(
            try report.migrations.values.map { (try UUID(protocolString: $0.migrationID), $0) },
            uniquingKeysWith: { first, _ in first })
        let heldVolumes =
            report.hasVolumes
            ? Set(try report.volumes.values.filter(\.present).map { try UUID(protocolString: $0.volumeID) }) : []

        let service = VMMigrationService(app: app)
        var outcome = MigrationOutcome()
        var ended: Set<UUID> = []
        for id in open {
            guard let observed = observations[id] else { continue }
            let applied = try await VMMigration.withLocked(id, on: db) {
                migration, vm, tx -> (migration: VMMigration, changed: Bool, moved: GuestIdentityAudit.Subject?)? in
                if let disk = migration.localDisk, agentID == migration.targetAgentID,
                    observed.role == .target, observed.phase == .arrived, migration.targetPhase != .arrived
                {
                    // For local disks ARRIVED is durable proof that the
                    // target saw the guest running after handover. It can
                    // shut down before this report arrives. Still require
                    // its identity and exact realized attachment together.
                    let guests = report.vms.values.filter { UUID(uuidString: $0.vmID) == migration.$vm.id }
                    let copies = report.volumes.values.filter { UUID(uuidString: $0.volumeID) == disk.volumeID }
                    guard guests.count == 1, let guest = guests.first,
                        guest.status == .running || guest.status == .shutdown, copies.count == 1,
                        let copy = copies.first, copy.present, copy.sizeBytes == disk.size,
                        UUID(uuidString: copy.attachedVmID) == migration.$vm.id, case .file = copy.attachment.value,
                        let replica = try await VolumeReplica.find(disk.replicaID, on: tx),
                        replica.diskAttachment == copy.attachment
                    else { return nil }
                }
                let before = (migration.sourceDirective, migration.targetDirective)
                guard try await record(observed, from: agentID, heldVolumes: heldVolumes, on: migration, db: tx)
                else { return nil }
                let moved = try await service.apply(migration, vm: vm, at: instant, on: tx)
                return (migration, before != (migration.sourceDirective, migration.targetDirective), moved)
            }
            guard let applied, let (migration, changed, moved) = applied else { continue }
            await service.audit(moved, by: migration)
            if !migration.status.isActive { ended.insert(migration.sourceAgentID) }
            guard changed else { continue }
            await service.settleReservation(migration)
            outcome.changed = true
            outcome.peers.formUnion(
                [migration.sourceAgentID, migration.targetAgentID].filter { $0 != agentID }.map(\.uuidString))
        }
        AgentDrainService(app: app).moveEnded(from: ended)
        return outcome
    }

    /// Copies one side's facts onto the row. False when they are not that
    /// side's to state.
    private func record(
        _ observed: ObservedVMMigration, from agentID: UUID, heldVolumes: Set<UUID>, on migration: VMMigration,
        db: any Database
    ) async throws -> Bool {
        guard UUID(uuidString: observed.vmID) == migration.$vm.id, let phase = VMMigrationSidePhase(observed.phase)
        else { return false }
        switch observed.role {
        case .source where migration.sourceAgentID == agentID:
            // A settled answer is final. Reports may arrive out of order.
            guard migration.sourcePhase != .released, migration.sourcePhase != .retained else { break }
            migration.sourcePhase = phase
            migration.transferredBytes = observed.optionalTransferredBytes ?? migration.transferredBytes
            migration.remainingBytes = observed.optionalRemainingBytes ?? migration.remainingBytes
            migration.downtimeMs = observed.optionalDowntimeMs ?? migration.downtimeMs
        case .target where migration.targetAgentID == agentID:
            if migration.targetPhase != .arrived, migration.targetPhase != .absent { migration.targetPhase = phase }
            if migration.status == .completing {
                let volumes = try await Volume.query(on: db).filter(\.$vm.$id == migration.$vm.id).all()
                migration.targetReady = volumes.allSatisfy { $0.id.map(heldVolumes.contains) == true }
            }
        default:
            app.logger.warning(
                "Ignoring a live-migration report from an agent that does not have that role",
                metadata: VMMigrationService(app: app).metadata(migration))
            return false
        }
        if migration.status.isActive, migration.error == nil, !migration.cancelRequested {
            migration.error = observed.optionalLastError
        }
        return true
    }
}
