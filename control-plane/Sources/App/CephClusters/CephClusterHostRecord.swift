import Fluent
import Foundation

/// What an agent last said about its host's part in the site's managed Ceph
/// cluster (STR-157).
final class CephClusterHostRecord: Model, @unchecked Sendable {
    static let schema = "ceph_cluster_hosts"

    /// How an operator had the host leave.
    enum Departure: String, Codable, Sendable {
        /// Ceph moves its data to the other hosts first.
        case moving
        /// It is broken for good, so its copies are written off.
        case lost
    }

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "cluster_id")
    var cluster: CephCluster

    @Parent(key: "agent_id")
    var agent: Agent

    /// The kernel's host name, by which Ceph's orchestrator knows the host.
    @Field(key: "hostname")
    var hostname: String

    /// Where the site's other hosts reach this one.
    @OptionalField(key: "address")
    var address: String?

    /// The network that `address` is in, in CIDR notation.
    @OptionalField(key: "network")
    var network: String?

    /// The orchestrator key that root accepts on the host.
    @OptionalField(key: "orchestrator_key")
    var orchestratorKey: String?

    @OptionalField(key: "last_error")
    var lastError: String?

    /// Whether Ceph's orchestrator has the host, as the storage controller said.
    @Field(key: "is_enrolled")
    var isEnrolled: Bool

    /// What the orchestrator says is wrong with the host.
    @OptionalField(key: "orchestrator_issue")
    var orchestratorIssue: String?

    /// Set until an operator lets the host in again, also after it is out.
    @OptionalEnum(key: "departure")
    var departure: Departure?

    @Field(key: "observed_at")
    var observedAt: Date

    init() {}

    init(clusterID: UUID, agentID: UUID) {
        self.$cluster.id = clusterID
        self.$agent.id = agentID
        self.isEnrolled = false
    }
}
