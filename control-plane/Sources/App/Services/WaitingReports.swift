import Foundation
import StratoShared
import SwiftProtobuf

/// The observed-state reports of one agent that are accepted but not applied yet,
/// in the order they came in.
///
/// An agent goes on reporting when its reports can't be applied fast enough, and
/// every report carries its complete inventory. A new one takes the place of the
/// last one that waits if it says everything that one says: then a busy replica
/// has less to do, and sees the newest state first. Otherwise it waits behind it,
/// up to `maximumDepth` and `maximumBytes`.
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

    static let maximumDepth = 16
    static let maximumBytes = 32 << 20
    /// For all agents of this replica together.
    static let maximumReplicaBytes = 256 << 20

    private(set) var reports: [Report] = []

    var bytes: Int { reports.reduce(0) { $0 + $1.bytes } }

    /// Where a new report goes. `tail` is the last place in the agent's lane:
    /// a report with something else behind it, such as the start of a new
    /// session, keeps its content.
    func placement(
        of envelope: MessageEnvelope, session: UUID?, bytes newBytes: Int, tail: UInt64?, replicaBytes: Int
    ) -> Placement {
        if let last = reports.last, last.lane == tail, last.session == session,
            let old = try? last.envelope.decode(as: ObservedStateReport.self),
            let new = try? envelope.decode(as: ObservedStateReport.self), new.saysEverything(in: old),
            bytes - last.bytes + newBytes <= Self.maximumBytes || reports.count == 1,
            replicaBytes - last.bytes + newBytes <= Self.maximumReplicaBytes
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
    /// must not hide is something that only the older one says: a failure, the
    /// end of a sandbox, a confirmed deletion, an acknowledgement, a step of a
    /// migration, a fact or status that the newer one couldn't read, or anything
    /// listed there that the newer one doesn't list.
    /// The last also keeps the inventory that `ObservedInventoryGuard` needs to
    /// have seen before it believes a loss.
    func saysEverything(in old: ObservedStateReport) -> Bool {
        agentID == old.agentID && hasSections(of: old) && isAsComplete(as: old)
            && Self.covers(old.vms.values, by: vms.values, id: \.vmID) { old, new in
                new.outcome.keeps(old.outcome) && (new.status != .unknown || old.status == .unknown)
                    && Self.hasFacts(
                        of: old, new,
                        [
                            \.hasGuestInfo, \.hasGuestAgentObservation, \.hasGuestConfigObservation, \.hasMemoryStats,
                            \.hasResourceTelemetry, \.hasAppliedNetworkInterfaceIds, \.hasGuestIdentityObservation,
                        ])
                    && (!old.hasGuestConfigFailedGeneration
                        || new.optionalGuestConfigFailedGeneration == old.guestConfigFailedGeneration)
            }
            && Self.covers(old.sandboxes.values, by: sandboxes.values, id: \.sandboxID) { old, new in
                new.outcome.keeps(old.outcome) && (new.status != .unknown || old.status == .unknown)
                    && (!old.hasExitCode || new.optionalExitCode == old.exitCode)
                    && Self.hasFacts(
                        of: old, new,
                        [
                            \.hasResourceTelemetry, \.hasIdleActivity, \.hasSuspension,
                            \.hasSuspensionStorageReservedBytes, \.hasSuspensionStorageEstimateBytes,
                        ])
            }
            && Self.covers(old.volumes.values, by: volumes.values, id: \.volumeID) { old, new in
                new.outcome.keeps(old.outcome)
                    && Self.hasFacts(
                        of: old, new,
                        [
                            \.hasAttachment, \.hasSizeBytes, \.hasIoLimits, \.hasBlockPolicy, \.hasIoObservedRate,
                            \.hasRestoreGeneration,
                        ])
            }
            && Self.covers(old.snapshots.values, by: snapshots.values, id: \.snapshotID) { old, new in
                new.outcome.keeps(old.outcome)
                    && Self.hasFacts(
                        of: old, new,
                        [
                            \.hasFacts, \.facts.hasSizeBytes, \.facts.hasCurrentSizeBytes, \.facts.hasStoragePath,
                            \.facts.hasArchitecture, \.facts.hasQemuVersion, \.facts.hasFirecrackerVersion,
                            \.facts.hasGuestControlProtocolVersion, \.facts.hasForkLayoutVersion,
                            \.facts.hasCpuTemplate, \.facts.hasGuestCredentialNotAfter, \.facts.hasExportSizeBytes,
                        ])
            }
            // A health report only lists the load balancers that changed.
            && Self.covers(old.loadBalancers.values, by: loadBalancers.values, id: \.id) {
                Self.covers($0.backends.values, by: $1.backends.values, id: \.id)
            }
            && Self.covers(old.networks.values, by: networks.values, id: \.id) {
                Self.hasFacts(of: $0, $1, [\.hasUplinkSwitch])
            }
            && Self.covers(old.securityGroups.values, by: securityGroups.values, id: \.id)
            && Self.covers(old.portMemberships.values, by: portMemberships.values, id: \.interfaceID)
            && old.confirmedAbsences.values.allSatisfy(confirmedAbsences.values.contains)
            && old.unrecognized.values.allSatisfy(unrecognized.values.contains)
            && keepsAcknowledgements(of: old) && keepsMigrations(of: old)
    }

    fileprivate struct Outcome {
        let failedGeneration: Int64?
        let error: String?
        let phase: String?

        /// A failure is settled only by an observation without a phase, so a
        /// retry that started since must not take the place of the failure.
        func keeps(_ old: Outcome) -> Bool {
            guard old.failedGeneration != nil || old.error != nil else { return true }
            return failedGeneration == old.failedGeneration && error == old.error
                && (phase == nil || old.phase != nil)
        }
    }

    private static func covers<Entry>(
        _ old: [Entry], by new: [Entry], id: (Entry) -> String, keeps: (Entry, Entry) -> Bool = { _, _ in true }
    ) -> Bool {
        let new = Dictionary(new.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        return old.allSatisfy { old in new[id(old)].map { keeps(old, $0) } ?? false }
    }

    /// Leaving out an optional fact means that it couldn't be read, and the
    /// control plane then keeps the one it has.
    private static func hasFacts<Entry>(of old: Entry, _ new: Entry, _ facts: [KeyPath<Entry, Bool>]) -> Bool {
        facts.allSatisfy { new[keyPath: $0] || !old[keyPath: $0] }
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
            && Self.keepsFields(of: old.optionalCephCluster, in: optionalCephCluster)
            && Self.keepsFields(of: old.optionalCephObserver, in: optionalCephObserver)
            && Self.keepsFields(of: old.optionalObjectStorage, in: optionalObjectStorage)
    }

    /// Whether `new` has every field and every list entry that `old` has, at any
    /// depth. A failed look at Ceph or object storage leaves out what it
    /// couldn't see. Few hosts have these sections, so the detour is affordable.
    private static func keepsFields<Section: Message>(of old: Section?, in new: Section?) -> Bool {
        guard let old else { return true }
        guard let new, let old = try? JSONSerialization.jsonObject(with: old.jsonUTF8Data()),
            let new = try? JSONSerialization.jsonObject(with: new.jsonUTF8Data())
        else { return false }
        return keepsFields(of: old, in: new)
    }

    private static func keepsFields(of old: Any, in new: Any) -> Bool {
        if let old = old as? [String: Any] {
            guard let new = new as? [String: Any] else { return false }
            return old.allSatisfy { key, value in new[key].map { keepsFields(of: value, in: $0) } ?? false }
        }
        guard let old = old as? [Any] else { return true }
        guard let new = new as? [Any] else { return false }
        return old.allSatisfy { entry in
            new.contains { identity(of: $0) == identity(of: entry) && keepsFields(of: entry, in: $0) }
        }
    }

    /// What names a list entry: the entry itself if it is plain text.
    private static func identity(of entry: Any) -> String? {
        guard let fields = entry as? [String: Any] else { return entry as? String }
        return ["id", "accountId", "bucketId", "keyId", "roleId", "hostname", "code"]
            .compactMap { fields[$0] }.first.map { "\($0)" }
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

extension ObservedVMState {
    fileprivate var outcome: ObservedStateReport.Outcome {
        .init(failedGeneration: optionalFailedGeneration, error: optionalLastError, phase: optionalConvergencePhase)
    }
}

extension ObservedSandboxState {
    fileprivate var outcome: ObservedStateReport.Outcome {
        .init(failedGeneration: optionalFailedGeneration, error: optionalLastError, phase: optionalConvergencePhase)
    }
}

extension ObservedVolumeState {
    fileprivate var outcome: ObservedStateReport.Outcome {
        .init(failedGeneration: optionalFailedGeneration, error: optionalLastError, phase: optionalConvergencePhase)
    }
}

extension ObservedSnapshotState {
    fileprivate var outcome: ObservedStateReport.Outcome {
        .init(failedGeneration: optionalFailedGeneration, error: optionalLastError, phase: optionalConvergencePhase)
    }
}
