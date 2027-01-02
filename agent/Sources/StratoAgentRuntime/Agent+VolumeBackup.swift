import Foundation
import Libvirt
import StratoAgentCore
import StratoShared

extension Agent {
    var backupJournal: VolumeBackupJournal { VolumeBackupJournal(root: configuration.vmStoragePath) }

    /// A lost acknowledgement of the inventory save can leave the completed
    /// receipt behind. Only the matching durable inventory permits retirement.
    func pendingBackup() throws -> VolumeBackup? {
        let journal = backupJournal
        guard let job = try journal.load() else { return nil }
        if job.phase == .completed, !snapshotInventoryUnreadable,
            let record = snapshotRecords[job.snapshot], record.kind == .volumeSnapshot,
            record.parentId == job.volume, record.facts.hasStoragePath
        {
            try journal.replace(job, with: nil)
            return nil
        }
        return job
    }

    func captureLiveVolume(
        _ desired: DesiredSnapshotState, backend: any StorageBackend, disk: DiskAttachment, bytes: Int64
    ) async throws -> String {
        let capability = AgentProtocolCompatibility.liveVolumeBackup
        guard configuration.protocolOffer.capabilities.contains(capability),
            protocolAgreement?.capabilities.contains(capability) == true,
            desired.capture.hasAttachedVmID, desired.hasVolumeStorage, desired.volumeStorage == .local,
            let local = backend as? FileSystemStorageBackend, case .file(let file) = disk.value,
            let service = libvirtService
        else { throw ConvergenceError.unsupported("live local volume backup is unavailable") }
        let vm = try UUID(protocolString: desired.capture.attachedVmID)
        let volume = try UUID(protocolString: desired.parentID)
        let snapshot = try UUID(protocolString: desired.snapshotID)
        guard cancellingBackup != snapshot else { throw ConvergenceError.blocked("volume backup cancelled") }
        guard drivingBackup == nil else { throw ConvergenceError.sourceNotReady("another backup is in progress") }
        drivingBackup = snapshot
        defer { drivingBackup = nil }
        let journal = backupJournal
        let existing = try pendingBackup()
        if existing == nil { initialBackupReservation = snapshot }
        defer { initialBackupReservation = nil }
        var job: VolumeBackup
        if let existing {
            guard existing.vm == vm, existing.snapshot == snapshot, existing.volume == volume else {
                throw ConvergenceError.blocked("another backup owns the host backup slot")
            }
            job = existing
            if job.phase == .completed { return try await local.publishPush(job) }
            if job.phase == .failed { throw ConvergenceError.unsupported("volume backup failed") }
        } else {
            job = VolumeBackup(
                snapshot: snapshot, volume: volume, vm: vm, domainID: try await service.backupDomainID(vm: vm),
                bytes: bytes)
        }
        let destination = try await local.pushDestination(job, preparing: existing == nil)
        let plan = try await service.planBackup(
            job, source: file.path, format: file.format.protocolValue, destination: destination)
        var witnessed = false
        if existing == nil {
            try await service.requireBackupIdle(job, plan: plan)
            guard !(await liveMigrationFreeze()).coversVolumeCapture(desired),
                let current = desiredVolumeStates[desired.parentID], current.hasAttachment,
                current.attachment.vmID == desired.capture.attachedVmID, current.sizeBytes == bytes,
                current.desiredStatus == .present, cancellingBackup != snapshot
            else { throw ConvergenceError.blocked("backup placement or disk size changed") }
            try Task.checkCancellation()
            try journal.replace(nil, with: job)
            do {
                try await service.beginBackup(job, plan: plan)
            } catch let error as LibvirtError where error.code != .operationTimeout {
                // A daemon refusal is distinct from a lost RPC response.
                try await service.requireBackupIdle(job, plan: plan)
                try await local.discardPush(job)
                try journal.replace(job, with: nil)
                throw error
            }
            witnessed = true
            let submitted = job
            job.phase = .copying
            try journal.replace(submitted, with: job)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
        while !shutdownRequested {
            guard ContinuousClock.now < deadline else {
                throw ConvergenceError.blocked("backup still running after one hour, retaining ownership")
            }
            try Task.checkCancellation()
            let progress = try await service.backupProgress(job, plan: plan, witnessed: witnessed)
            switch progress {
            case .running:
                witnessed = true
                if job.phase == .submitting {
                    let submitted = job
                    job.phase = .copying
                    try journal.replace(submitted, with: job)
                }
                try await Task.sleep(for: .seconds(1))
                continue
            case .unknown:
                // A lost begin response might still have an outstanding writer.
                guard job.phase != .submitting else {
                    throw ConvergenceError.blocked("backup submission is ambiguous, retaining ownership")
                }
            case .failed, .completed: break
            }
            // Never retire staging or publish while a block job may still own the disk.
            try await service.requireBackupIdle(job, plan: plan)
            let previous = job
            if case .completed = progress, cancellingBackup != snapshot {
                job.phase = .completed
                try journal.replace(previous, with: job)
                return try await local.publishPush(job)
            }
            job.phase = .failed
            try journal.replace(previous, with: job)
            try await local.discardPush(job)
            throw ConvergenceError.unsupported("volume backup cancelled, failed or missing completion evidence")
        }
        throw CancellationError()
    }

    /// An unrecorded push is absent from normal snapshot inventory. Reconcile
    /// explicit deletion here too. Never abort a domain-wide job by inference.
    func reconcileBackupDeletion(_ message: DesiredStateMessage) async {
        do {
            let pending = try pendingBackup()
            guard let candidate = drivingBackup ?? pending?.snapshot else { return }
            let id = candidate.uuidString
            let deleting = message.snapshots.values.contains {
                $0.snapshotID == id && $0.kind == .volumeSnapshot && $0.desiredStatus == .absent
            } || message.tombstones.values.contains { $0.kind == .volumeSnapshot && $0.workloadID == id }
            guard deleting else { return }
            cancellingBackup = candidate
            guard let job = pending, drivingBackup == nil else { return }
            drivingBackup = job.snapshot
            defer { drivingBackup = nil }
            let backend = try await requireStorageBackend(volumeId: job.volume.uuidString, volumeStorage: .local)
            guard let local = backend as? FileSystemStorageBackend else { return }
            if job.phase == .copying || job.phase == .submitting {
                guard let service = libvirtService else { return }
                if try await service.backupWriterStopped(job) {
                    try await local.discardPush(job)
                    try backupJournal.replace(job, with: nil)
                    cancellingBackup = nil
                    return
                }
                guard let disk = try await local.inspectVolume(volumeId: job.volume.uuidString),
                    case .file(let file) = disk.value
                else { return }
                let destination = try await local.pushDestination(job, preparing: false)
                let plan = try await service.planBackup(
                    job, source: file.path, format: file.format.protocolValue, destination: destination)
                if job.phase == .submitting {
                    guard case .running = try await service.backupProgress(job, plan: plan, witnessed: false)
                    else { return }
                    var copying = job
                    copying.phase = .copying
                    try backupJournal.replace(job, with: copying)
                    return
                }
                try await service.requireBackupIdle(job, plan: plan)
            }
            try await local.discardPush(job)
            if job.phase == .completed {
                try await local.deleteSnapshot(volumeId: job.volume.uuidString, snapshotId: id)
            }
            try backupJournal.replace(job, with: nil)
            cancellingBackup = nil
        } catch {
            logger.warning(
                "Holding volume backup for recovery", metadata: ["error": .string(String(describing: error))])
        }
    }
}
