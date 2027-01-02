import Fluent
import Foundation
import NIOConcurrencyHelpers
import StratoShared

/// What one report may leave out, and what the next one may: the agent's settled
/// observations next to the row versions read for this report.
///
/// An agent's reports are applied one after the other, so the lock only covers
/// the hand-over between this report's transactions.
final class ReportMemory: Sendable {
    let versions: InventoryVersions
    private let box: NIOLockedValueBox<SettledObservations>

    /// Rows that are no longer on the agent are forgotten here.
    init(_ settled: SettledObservations, versions: InventoryVersions) {
        var settled = settled
        settled.keep(only: versions)
        self.versions = versions
        box = NIOLockedValueBox(settled)
    }

    var settled: SettledObservations { box.withLockedValue { $0 } }

    struct Due: Sendable {
        /// Changed, missing from the report, or with something outstanding.
        var vms: Set<UUID> = []
        var volumes: Set<UUID> = []
        /// Reported as they already are. Only their telemetry may be new.
        var settledVMs: [UUID] = []
    }

    /// Which VMs and volumes the report has to be applied to.
    func due(in report: ObservedStateReport, reportedVMs: [UUID: ObservedVMState]) throws -> Due {
        var due = Due()
        // A VM is judged by its boot volume, which this same report may change.
        var vmsWithDueVolumes: Set<UUID> = []
        if report.hasVolumes {
            let observed = Dictionary(
                try report.volumes.values.map { (try UUID(protocolString: $0.volumeID), $0) },
                uniquingKeysWith: { first, _ in first })
            due.volumes = try pending(.volume, in: observed, digest: SettledObservations.digest(of:))
            for id in due.volumes {
                if let vmID = versions.rows[.init(kind: .volume, id: id)]?.vmID { vmsWithDueVolumes.insert(vmID) }
            }
        }
        due.vms = try pending(.vm, in: reportedVMs) {
            try SettledObservations.digest(of: $0, withVolumes: report.hasVolumes)
        }
        let placed = versions.ids(.vm)
        due.vms.formUnion(vmsWithDueVolumes.intersection(placed))
        due.settledVMs = placed.subtracting(due.vms).sorted { $0.uuidString < $1.uuidString }
        return due
    }

    func dueSnapshots(_ kind: WorkloadKind, reported: [UUID: ObservedSnapshotState]) throws -> Set<UUID> {
        try pending(kind, in: reported, digest: SettledObservations.digest(of:))
    }

    private func pending<Observed>(
        _ kind: WorkloadKind, in reported: [UUID: Observed], digest: (Observed) throws -> Data
    ) throws -> Set<UUID> {
        let settled = self.settled
        var pending: Set<UUID> = []
        for (key, row) in versions.rows where key.kind == kind {
            guard let observed = reported[key.id] else {
                pending.insert(key.id)
                continue
            }
            // The comparison with the row comes first: it is the cheap one.
            guard let entry = settled.entries[key], entry.version == row.version, entry.digest == (try digest(observed))
            else {
                pending.insert(key.id)
                continue
            }
        }
        // If applying one fails, it must not count as settled.
        box.withLockedValue { settled in
            for id in pending { settled.settle(.init(kind: kind, id: id), nil) }
        }
        return pending
    }

    /// `version` is the row's after the apply. The other rows keep the version
    /// from the start of the report: if the apply or anyone else changed one of
    /// them since, the next report applies the entry again.
    func settle(_ kind: WorkloadKind, _ id: UUID, at version: String, _ digest: Data, telemetry: VMTelemetry? = nil) {
        let key = SettledObservations.Key(kind: kind, id: id)
        guard let row = versions.rows[key] else { return }
        let entry = SettledObservations.Entry(
            version: .init(row: version, dependencies: row.version.dependencies), digest: digest, telemetry: telemetry)
        box.withLockedValue { $0.settle(key, entry) }
    }

    /// Exports and stores the telemetry of VMs that the report says nothing else
    /// new about.
    func recordTelemetry(
        of vmIDs: [UUID], in reported: [UUID: ObservedVMState], from agentID: String,
        at instant: ClusterInstant, on db: any Database
    ) async throws {
        var updated: [UUID: SettledObservations.Entry] = [:]
        var changes: [VMTelemetry.Change] = []
        let settled = self.settled
        for id in vmIDs {
            guard let observed = reported[id] else { continue }
            Telemetry.recordWorkloadResourceTelemetry(
                agentID: agentID, workloadID: id.uuidString, kind: .vm,
                telemetry: observed.optionalResourceTelemetry, balloon: observed.optionalMemoryStats)
            guard var entry = settled.entries[.init(kind: .vm, id: id)],
                let change = entry.telemetry?.adopt(observed, id: id, version: entry.version.row)
            else { continue }
            changes.append(change)
            updated[id] = entry
        }
        guard !changes.isEmpty else { return }
        // Forgotten first: a VM that the write doesn't reach is applied in full
        // next time, as is every one of them if the write fails.
        box.withLockedValue { settled in
            for id in updated.keys { settled.settle(.init(kind: .vm, id: id), nil) }
        }
        let versions = try await VMTelemetry.write(changes, at: instant, on: db)
        box.withLockedValue { settled in
            for (id, version) in versions {
                guard var entry = updated[id] else { continue }
                entry.version.row = version
                settled.settle(.init(kind: .vm, id: id), entry)
            }
        }
    }
}
