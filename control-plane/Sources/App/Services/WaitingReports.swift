import Foundation
import StratoShared

/// The observed-state reports of one agent that are accepted but not applied yet,
/// in the order they came in.
///
/// Normally this holds one report for a moment. When PostgreSQL falls behind, an
/// agent keeps sending, and every report carries its complete inventory. From
/// `mergeDepth` on, a new report takes the place of the last one that waits, if
/// it says everything that one says. If it doesn't, it waits behind it, up to
/// `maximumDepth` and `maximumBytes`.
struct WaitingReports {
    struct Report {
        /// The place in the agent's lane that applies this report.
        let lane: UInt64
        var envelope: MessageEnvelope
        let session: UUID?
        var bytes: Int
        /// When the oldest report that this one stands for came in.
        let since: ContinuousClock.Instant
    }

    enum Placement: Equatable {
        /// At the end, with its own place in the lane.
        case last
        /// Instead of the report that waits at this place.
        case merged(into: UInt64)
        /// There is no room. The agent has to reconnect and report again.
        case refused
    }

    static let mergeDepth = 4
    static let maximumDepth = 16
    static let maximumBytes = 32 << 20
    /// For all agents of this replica together. From half of it on, reports are
    /// merged at any depth.
    static let maximumReplicaBytes = 256 << 20

    private(set) var reports: [Report] = []

    var bytes: Int { reports.reduce(0) { $0 + $1.bytes } }

    /// Where a new report goes. `tail` is the last place in the agent's lane:
    /// a report with something else behind it, such as the start of a new
    /// session, keeps its content.
    func placement(
        of envelope: MessageEnvelope, session: UUID?, bytes newBytes: Int, tail: UInt64?, replicaBytes: Int
    ) -> Placement {
        let mustMerge = reports.count >= Self.mergeDepth || replicaBytes + newBytes > Self.maximumReplicaBytes / 2
        if mustMerge, let last = reports.last, last.lane == tail, last.session == session,
            let old = try? last.envelope.decode(as: ObservedStateReport.self),
            let new = try? envelope.decode(as: ObservedStateReport.self), new.saysEverything(in: old)
        {
            return .merged(into: last.lane)
        }
        guard reports.count < Self.maximumDepth, bytes + newBytes <= Self.maximumBytes || reports.isEmpty,
            replicaBytes + newBytes <= Self.maximumReplicaBytes
        else { return .refused }
        return .last
    }

    mutating func append(_ report: Report) { reports.append(report) }

    mutating func replace(at lane: UInt64, with envelope: MessageEnvelope, bytes: Int) {
        guard let index = reports.firstIndex(where: { $0.lane == lane }) else { return }
        reports[index].envelope = envelope
        reports[index].bytes = bytes
    }

    mutating func take(_ lane: UInt64) -> Report? {
        reports.firstIndex { $0.lane == lane }.map { reports.remove(at: $0) }
    }
}

extension ObservedStateReport {
    /// Whether applying only this report, and not an older one of the same
    /// session before it, loses nothing that matters.
    ///
    /// A report is a complete picture, so the newer one normally wins. What it
    /// must not hide is an outcome that only the older one has: a failure, the
    /// end of a sandbox, a confirmed deletion, an acknowledgement, a step of a
    /// migration, or a section that the newer one doesn't know.
    func saysEverything(in old: ObservedStateReport) -> Bool {
        guard agentID == old.agentID, hasSections(of: old), isAsComplete(as: old) else { return false }

        let newVMs = Dictionary(vms.values.map { ($0.vmID, $0) }, uniquingKeysWith: { first, _ in first })
        let keepsVMs = old.vms.values.allSatisfy { old in
            let new = newVMs[old.vmID]
            return Self.keepsOutcome(
                generation: old.optionalFailedGeneration, error: old.optionalLastError,
                in: new.map { ($0.optionalFailedGeneration, $0.optionalLastError) })
                && (!old.hasGuestConfigFailedGeneration
                    || new?.optionalGuestConfigFailedGeneration == old.guestConfigFailedGeneration)
        }
        let newSandboxes = Dictionary(
            sandboxes.values.map { ($0.sandboxID, $0) }, uniquingKeysWith: { first, _ in first })
        let keepsSandboxes = old.sandboxes.values.allSatisfy { old in
            let new = newSandboxes[old.sandboxID]
            return Self.keepsOutcome(
                generation: old.optionalFailedGeneration, error: old.optionalLastError,
                in: new.map { ($0.optionalFailedGeneration, $0.optionalLastError) })
                && (!old.hasExitCode || new?.optionalExitCode == old.exitCode)
        }
        let newVolumes = Dictionary(volumes.values.map { ($0.volumeID, $0) }, uniquingKeysWith: { first, _ in first })
        let keepsVolumes = old.volumes.values.allSatisfy { old in
            Self.keepsOutcome(
                generation: old.optionalFailedGeneration, error: old.optionalLastError,
                in: newVolumes[old.volumeID].map { ($0.optionalFailedGeneration, $0.optionalLastError) })
        }
        let newSnapshots = Dictionary(
            snapshots.values.map { ($0.snapshotID, $0) }, uniquingKeysWith: { first, _ in first })
        let keepsSnapshots = old.snapshots.values.allSatisfy { old in
            Self.keepsOutcome(
                generation: old.optionalFailedGeneration, error: old.optionalLastError,
                in: newSnapshots[old.snapshotID].map { ($0.optionalFailedGeneration, $0.optionalLastError) })
        }
        guard keepsVMs, keepsSandboxes, keepsVolumes, keepsSnapshots else { return false }

        return old.confirmedAbsences.values.allSatisfy(confirmedAbsences.values.contains)
            && old.unrecognized.values.allSatisfy(unrecognized.values.contains)
            && keepsAcknowledgements(of: old) && keepsMigrations(of: old)
    }

    /// An outcome is kept if it is still there, unchanged. A resource that is gone
    /// by now has a later outcome: its absence.
    private static func keepsOutcome(
        generation: Int64?, error: String?, in new: (generation: Int64?, error: String?)?
    ) -> Bool {
        guard generation != nil || error != nil else { return true }
        guard let new else { return false }
        return new.generation == generation && new.error == error
    }

    private func hasSections(of old: ObservedStateReport) -> Bool {
        (hasVolumes || !old.hasVolumes) && (hasSnapshots || !old.hasSnapshots)
            && (hasLoadBalancers || !old.hasLoadBalancers) && (hasNetworks || !old.hasNetworks)
            && (hasSecurityGroups || !old.hasSecurityGroups)
            && (hasPortMemberships || !old.hasPortMemberships)
            && (hasStorageDevices || !old.hasStorageDevices)
            && (hasResourceEnforcement || !old.hasResourceEnforcement)
            && (hasHostResourceTelemetry || !old.hasHostResourceTelemetry)
            && (hasAgentUpdateStatus || !old.hasAgentUpdateStatus)
            && (hasTeardownRefusal || !old.hasTeardownRefusal)
            && (hasCephCluster || !old.hasCephCluster) && (hasCephObserver || !old.hasCephObserver)
            && (hasObjectStorage || !old.hasObjectStorage)
    }

    private func isAsComplete(as old: ObservedStateReport) -> Bool {
        let isComplete = !hasManifestStatus || manifestStatus.inventoryComplete
        return isComplete || (old.hasManifestStatus && !old.manifestStatus.inventoryComplete)
    }

    /// The control plane takes acknowledgements by sequence number, and one only
    /// counts for the generation it names.
    private func keepsAcknowledgements(of old: ObservedStateReport) -> Bool {
        guard old.hasResourceEnforcement else { return true }
        let new = resourceEnforcement
        guard new.agentBootID == old.resourceEnforcement.agentBootID,
            new.sequence > old.resourceEnforcement.sequence,
            new.inventoryComplete || !old.resourceEnforcement.inventoryComplete
        else { return false }
        return old.resourceEnforcement.acknowledgements.values.allSatisfy(new.acknowledgements.values.contains)
    }

    private func keepsMigrations(of old: ObservedStateReport) -> Bool {
        old.migrations.values.allSatisfy { old in
            migrations.values.contains {
                $0.migrationID == old.migrationID && $0.role == old.role && $0.phase == old.phase
                    && $0.optionalLastError == old.optionalLastError
            }
        }
    }
}
