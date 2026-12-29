import Fluent
import Foundation
import StratoShared
import Vapor

enum CephClusterHealth: String, Codable, CaseIterable, Sendable {
    case unknown
    case ok
    case warning
    case error
}

/// A site's Ceph cluster: an external one that an operator registered
/// (STR-155), or a `managed` one that Strato creates on the site's hosts and
/// runs (STR-157).
///
/// The generation and what belongs to it are a managed cluster's alone.
final class CephCluster: Model, @unchecked Sendable {
    static let schema = "ceph_clusters"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "site_id")
    var site: Site

    @Field(key: "fsid")
    var fsid: String

    @Field(key: "managed")
    var managed: Bool

    @Field(key: "mon_endpoints")
    var monEndpoints: [String]

    /// Observer identity used for cluster health and capacity probes. Tenant
    /// volume I/O uses the project-specific identity below instead.
    @Field(key: "client_name")
    var clientName: String

    /// Nil for a managed cluster: its admin keyring never leaves the hosts.
    @OptionalParent(key: "keyring_secret_ref")
    var keyringSecret: StoredSecret?

    @Enum(key: "health")
    var health: CephClusterHealth

    @OptionalField(key: "capacity_bytes")
    var capacityBytes: Int64?

    @OptionalField(key: "used_bytes")
    var usedBytes: Int64?

    @OptionalField(key: "observed_at")
    var observedAt: Date?

    /// What Ceph itself last said about the cluster.
    @OptionalField(key: "status_details")
    var statusDetails: CephClusterStatusDetails?

    /// Why the last look at an external cluster failed.
    @OptionalField(key: "observation_error")
    var observationError: String?

    // MARK: Managed clusters

    /// The hosts, disks and projects it is to have.
    @OptionalField(key: "plan")
    var plan: CephClusterPlan?

    /// The disks and the pool that it has.
    @OptionalField(key: "contents")
    var contents: CephClusterContents?

    /// The one agent that holds the cluster's admin keyring and gives Ceph
    /// orders. See `StorageControllerAuthority`.
    @OptionalParent(key: "storage_controller_agent_id")
    var storageControllerAgent: Agent?

    /// The image that Ceph's daemons run from.
    @OptionalField(key: "container_image")
    var containerImage: String?

    /// The network that OSDs copy data to each other on, in CIDR notation.
    @OptionalField(key: "cluster_network")
    var clusterNetwork: String?

    /// The public SSH key with which the cluster's orchestrator logs in to the
    /// site's hosts.
    @OptionalField(key: "orchestrator_key")
    var orchestratorKey: String?

    /// When the storage controller first reported the cluster. Never created
    /// again after that.
    @OptionalField(key: "bootstrapped_at")
    var bootstrappedAt: Date?

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    @OptionalField(key: "convergence_phase")
    var convergencePhase: String?

    @OptionalField(key: "last_error")
    var lastError: String?

    @OptionalField(key: "failed_generation")
    var failedGeneration: Int64?

    @OptionalField(key: "last_error_at")
    var lastErrorAt: Date?

    @OptionalField(key: "convergence_deadline")
    var convergenceDeadline: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        siteID: UUID,
        fsid: String,
        managed: Bool = false,
        monEndpoints: [String],
        clientName: String,
        keyringSecretRef: UUID?,
        health: CephClusterHealth = .unknown,
        capacityBytes: Int64? = nil,
        usedBytes: Int64? = nil,
        observedAt: Date? = nil
    ) {
        self.id = id
        self.$site.id = siteID
        self.fsid = fsid
        self.managed = managed
        self.generation = 1
        self.observedGeneration = 0
        self.monEndpoints = monEndpoints
        self.clientName = clientName
        self.$keyringSecret.id = keyringSecretRef
        self.health = health
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
        self.observedAt = observedAt
    }
}

extension CephCluster: ConvergenceDerived {
    var desiredSatisfied: Bool { bootstrappedAt != nil }
}

/// One thing Ceph complains about.
struct CephHealthCheckResponse: Content, Equatable {
    /// Ceph's name for the check, such as `OSD_DOWN`.
    let code: String
    let severity: CephClusterHealth
    let summary: String
}

/// Data that Ceph is moving or copying. An object counts once for each of its
/// copies.
struct CephRecoveryResponse: Content, Equatable {
    let totalCopies: Int64
    /// Copies that a disk or host took with it.
    let missingCopies: Int64
    /// Copies that are to move to another disk.
    let misplacedCopies: Int64
    let bytesPerSecond: Int64
}

/// The parts of `ceph status` that Strato keeps.
struct CephClusterStatusDetails: Content, Equatable {
    let checks: [CephHealthCheckResponse]
    let monCount: Int
    let monQuorumCount: Int
    let osdCount: Int
    let osdUpCount: Int
    let osdInCount: Int
    /// Nil while every copy is where it belongs.
    let recovery: CephRecoveryResponse?

    init(_ status: ObservedCephStatus) {
        checks = status.checks.values.map {
            CephHealthCheckResponse(code: $0.code, severity: CephClusterHealth($0.severity), summary: $0.summary)
        }
        monCount = Int(status.monCount)
        monQuorumCount = Int(status.monQuorumCount)
        osdCount = Int(status.osdCount)
        osdUpCount = Int(status.osdUpCount)
        osdInCount = Int(status.osdInCount)
        recovery = status.optionalRecovery.map {
            CephRecoveryResponse(
                totalCopies: $0.totalCopies, missingCopies: $0.missingCopies, misplacedCopies: $0.misplacedCopies,
                bytesPerSecond: $0.bytesPerSecond)
        }
    }
}

/// What a managed cluster consists of, as its storage controller last saw it.
struct CephClusterContents: Codable, Equatable {
    struct OSD: Codable, Equatable {
        let id: Int
        /// Nil for one that belongs to no agent of the site.
        let agentID: UUID?
        let hostname: String?
        let devicePath: String?
        let isUp: Bool
        let isIn: Bool
        let capacityBytes: Int64
        let usedBytes: Int64
        // These and the optional ones below are missing in what an older control
        // plane recorded.
        /// Whether only its number is left, for the next disk of the host.
        var isDestroyed: Bool?
        /// The placement groups that Ceph still has to move off it.
        var remainingGroups: Int?
    }

    struct Upgrade: Codable, Equatable {
        /// That of the request in the plan.
        let attempt: Int64
        let isDone: Bool
        let progress: String?
        let message: String?
        let error: String?
    }

    struct Pool: Codable, Equatable {
        let name: String
        let storedBytes: Int64
        let availableBytes: Int64
    }

    struct ObjectGateway: Codable, Equatable {
        let isRunning: Bool
        /// The hosts whose gateway runs.
        let hostnames: [String]
        let lastError: String?
    }

    var osds: [OSD]
    var pool: Pool?
    /// The names of the project identities that work.
    var clients: [String]
    /// Ceph's daemons on each host that is leaving, by the host's name.
    var remainingDaemons: [String: Int]?
    var version: String?
    var upgrade: Upgrade?
    var objectGateway: ObjectGateway?
}

extension CephClusterHealth {
    init(_ status: CephHealthStatus) {
        self =
            switch status {
            case .ok: .ok
            case .warning: .warning
            case .error: .error
            case .unspecified, .UNRECOGNIZED: .unknown
            }
    }
}

extension CephCluster {
    /// Records what Ceph said about the cluster at `now`.
    func record(_ status: ObservedCephStatus, at now: Date) {
        health = CephClusterHealth(status.health)
        capacityBytes = max(0, status.capacityBytes)
        // Ceph samples the two at different moments.
        usedBytes = min(max(0, status.usedBytes), max(0, status.capacityBytes))
        statusDetails = CephClusterStatusDetails(status)
        observationError = nil
        observedAt = now
    }
}

struct CephClusterResponse: Content {
    let id: UUID?
    let siteId: UUID
    let fsid: String
    let managed: Bool
    let monEndpoints: [String]
    let clientName: String
    let hasCredential: Bool
    let health: CephClusterHealth
    let capacityBytes: Int64?
    let usedBytes: Int64?
    let observedAt: Date?
    /// Observed cluster usage judged against the admission ceiling. Distinct
    /// from every quota's provisioned bytes (STR-163).
    let capacity: CephCapacityAssessment
    /// Absent until something looked at the cluster.
    let status: CephClusterStatusDetails?
    /// Why the last look at an external cluster failed. The other observations
    /// are then from an earlier one.
    let observationError: String?
    /// Set for a cluster that Strato runs.
    let management: ManagedCephClusterResponse?
    let createdAt: Date?
    let updatedAt: Date?

    /// `now` must come from ``ClusterClock`` so staleness is judged on the
    /// database's clock, not a replica's.
    init(from cluster: CephCluster, management: ManagedCephClusterResponse? = nil, at now: Date) {
        id = cluster.id
        siteId = cluster.$site.id
        fsid = cluster.fsid
        managed = cluster.managed
        monEndpoints = cluster.monEndpoints
        clientName = cluster.clientName
        hasCredential = cluster.$keyringSecret.id != nil
        health = cluster.health
        capacityBytes = cluster.capacityBytes
        usedBytes = cluster.usedBytes
        observedAt = cluster.observedAt
        capacity = CephCapacityAdmission.assess(cluster, at: now)
        status = cluster.statusDetails
        observationError = cluster.observationError
        self.management = management
        createdAt = cluster.createdAt
        updatedAt = cluster.updatedAt
    }
}
