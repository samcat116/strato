import Fluent
import Foundation
import StratoShared
import Vapor

/// Whether a Ceph cluster's last observed usage still leaves room for new
/// storage commitments.
enum CephCapacityState: String, Codable, CaseIterable, Sendable {
    /// No `ceph df` observation has been recorded for the cluster.
    case unobserved
    /// The last observation is older than
    /// ``CephCapacityAdmission/observationStaleAfter``.
    case stale
    /// Observed usage is below the admission ceiling.
    case available
    /// Observed usage is at or above the admission ceiling, or Ceph says that
    /// one of its disks is nearly full.
    case nearFull = "near_full"
    /// A disk is so full that Ceph takes no more writes, not even for volumes
    /// that exist.
    case full
    /// The cluster is one that Strato runs, and it doesn't know the project yet.
    /// Only a project's pool can be in this state, not a cluster.
    case preparing
}

/// The cluster-capacity half of storage admission for Ceph pools (STR-163).
///
/// Quota and capacity answer different questions. ``QuotaEnforcementService``
/// charges *provisioned* bytes, which is the predictable number for tenants
/// but says nothing about the cluster: RBD images are thin, so a project can
/// sit at its quota while consuming almost nothing, and Ceph's `full_ratio` is
/// a cluster-wide property that every project and organization in the site
/// shares. This check refuses new storage commitments once the cluster's
/// observed raw usage reaches the admission ceiling, whatever quota says.
///
/// The ceiling is a usage *ratio*, not a projection of the request: a new thin
/// image consumes nothing when it is created, so adding its provisioned size
/// to observed usage would refuse creates that cost the cluster nothing.
///
/// The storage controller observes a cluster that Strato runs, and
/// ``ExternalCephObserver`` has an agent look at any other.
///
/// Missing or stale observations fail open. Ceph itself stops writes at
/// `full_ratio`, so a stalled observer degrades to the behavior before this
/// check existed rather than blocking every Ceph create.
enum CephCapacityAdmission {
    /// Ceph's default `mon_osd_nearfull_ratio`. Refusing new volumes here
    /// leaves the band up to the default `full_ratio` (0.95) for existing
    /// volumes to keep growing into.
    static let admissionCeilingRatio = 0.85

    /// How long a capacity observation stays authoritative.
    static let observationStaleAfter: TimeInterval = 15 * 60

    /// Assesses a cluster's last observation at `now`, which must come from
    /// ``ClusterClock`` rather than a replica's wall clock.
    static func assess(_ cluster: CephCluster, at now: Date) -> CephCapacityAssessment {
        assess(
            capacityBytes: cluster.capacityBytes, usedBytes: cluster.usedBytes,
            observedAt: cluster.observedAt, checks: Set(cluster.statusDetails?.checks.map(\.code) ?? []), at: now)
    }

    static func assess(
        capacityBytes: Int64?, usedBytes: Int64?, observedAt: Date?, checks: Set<String> = [], at now: Date
    ) -> CephCapacityAssessment {
        guard let capacityBytes, capacityBytes > 0, let usedBytes, let observedAt else {
            return CephCapacityAssessment(
                state: .unobserved, capacityBytes: capacityBytes, usedBytes: usedBytes,
                usedRatio: nil, observedAt: observedAt)
        }
        let usedRatio = Double(usedBytes) / Double(capacityBytes)
        let signals = checks.compactMap { CephCapacitySignal(code: $0) }
        let state: CephCapacityState
        if now.timeIntervalSince(observedAt) > observationStaleAfter {
            state = .stale
        } else if signals.contains(.full) {
            state = .full
        } else if usedRatio >= admissionCeilingRatio || signals.contains(.nearFull) {
            state = .nearFull
        } else {
            state = .available
        }
        return CephCapacityAssessment(
            state: state, capacityBytes: capacityBytes, usedBytes: usedBytes,
            usedRatio: usedRatio, observedAt: observedAt)
    }

    /// The assessment for the cluster backing `pool`, or nil for a host-local
    /// pool (or a Ceph pool whose cluster row is gone).
    static func assess(pool: StoragePool, on db: any Database) async throws -> CephCapacityAssessment? {
        guard pool.mode == .ceph, let clusterID = pool.$cephCluster.id,
            let cluster = try await CephCluster.find(clusterID, on: db)
        else { return nil }
        let instant = try await ClusterClock.read(on: db)
        let assessment = assess(cluster, at: instant.date)
        if let accessID = pool.$cephProjectAccess.id,
            let access = try await CephProjectAccess.find(accessID, on: db), !access.isReady(in: cluster)
        {
            return CephCapacityAssessment(
                state: .preparing, capacityBytes: assessment.capacityBytes, usedBytes: assessment.usedBytes,
                usedRatio: assessment.usedRatio, observedAt: assessment.observedAt)
        }
        return assessment
    }

    /// Refuses a new storage commitment in `pool` when its Ceph cluster is past
    /// the admission ceiling. Host-local pools always pass. Call wherever a
    /// Ceph-pool storage commitment is charged against quota: volume create,
    /// VM boot volume, clone, grow, and snapshot.
    static func requireHeadroom(
        in pool: StoragePool?, for operation: String, on db: any Database, logger: Logger? = nil
    ) async throws {
        guard let pool, let assessment = try await assess(pool: pool, on: db) else { return }
        if assessment.state == .stale {
            logger?.warning(
                "Ceph capacity observation is stale; admitting without a capacity check",
                metadata: [
                    "storagePool": .string(pool.name),
                    "observedAt": .string(assessment.observedAt.map { "\($0)" } ?? ""),
                ])
        }
        if let refusal = refusal(assessment, by: "Storage pool '\(pool.name)'", of: operation) { throw refusal }
    }

    /// Why `subject`, which is on the assessed cluster, can't accept `operation`. Nil
    /// if it can.
    static func refusal(_ assessment: CephCapacityAssessment, by subject: String, of operation: String) -> Abort? {
        switch assessment.state {
        case .available, .unobserved, .stale:
            return nil
        case .preparing:
            return Abort(
                .conflict,
                reason: "\(subject) cannot accept \(operation) yet: its Ceph cluster is still being "
                    + "told about the project. Try again in a minute.")
        case .full:
            return Abort(
                .conflict,
                reason: "\(subject) cannot accept \(operation): a disk of its Ceph cluster is full, "
                    + "so the cluster takes no writes at all. An operator has to add capacity or free space.")
        case .nearFull where (assessment.usedRatio ?? 1) < admissionCeilingRatio:
            return Abort(
                .conflict,
                reason: "\(subject) cannot accept \(operation): a disk of its Ceph cluster is nearly "
                    + "full. This is separate from your quota; an operator has to add capacity or free space.")
        case .nearFull:
            let percent = Int(((assessment.usedRatio ?? 1) * 100).rounded(.down))
            let ceiling = Int((admissionCeilingRatio * 100).rounded())
            return Abort(
                .conflict,
                reason:
                    "\(subject) cannot accept \(operation): its Ceph cluster is \(percent)% full, "
                    + "at or above the \(ceiling)% admission limit. This is separate from your quota; "
                    + "an operator has to add capacity or free space in the cluster.")
        }
    }
}

/// A Ceph cluster's observed usage, as distinct from any quota's provisioned
/// bytes.
struct CephCapacityAssessment: Content, Equatable {
    let state: CephCapacityState
    let capacityBytes: Int64?
    let usedBytes: Int64?
    /// `usedBytes / capacityBytes` from the last observation.
    let usedRatio: Double?
    let observedAt: Date?
    let admissionCeilingRatio: Double
    /// Whether new volumes, clones, grows and snapshots are admitted.
    let acceptsNewStorage: Bool

    init(
        state: CephCapacityState, capacityBytes: Int64?, usedBytes: Int64?, usedRatio: Double?,
        observedAt: Date?
    ) {
        self.state = state
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
        self.usedRatio = usedRatio
        self.observedAt = observedAt
        self.admissionCeilingRatio = CephCapacityAdmission.admissionCeilingRatio
        self.acceptsNewStorage = state != .nearFull && state != .full && state != .preparing
    }
}

/// What a project member sees about a Ceph pool's cluster: whether it is
/// admitting new storage, without another tenant's byte counts.
struct StoragePoolCapacityStatus: Content, Equatable {
    let state: CephCapacityState
    let acceptsNewStorage: Bool

    init(_ assessment: CephCapacityAssessment) {
        state = assessment.state
        acceptsNewStorage = assessment.acceptsNewStorage
    }
}
