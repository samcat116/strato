import Foundation

/// What a host does for the Ceph cluster that Strato runs at its site (STR-157,
/// ADR 0002).
public typealias DesiredCephCluster = Strato_Agent_V1_DesiredCephCluster
extension Strato_Agent_V1_DesiredCephCluster {

    public init(
        clusterId: UUID, fsid: UUID, generation: Int64, orchestratorKey: String? = nil,
        controller: DesiredCephController? = nil
    ) {
        self.init()
        self.clusterID = clusterId.uuidString
        self.fsid = fsid.uuidString
        self.generation = generation
        self.optionalOrchestratorKey = orchestratorKey
        self.optionalController = controller
    }

}

/// The storage controller's part of a `DesiredCephCluster`.
public typealias DesiredCephController = Strato_Agent_V1_DesiredCephController
extension Strato_Agent_V1_DesiredCephController {

    public init(containerImage: String, clusterNetwork: String? = nil, needsBootstrap: Bool) {
        self.init()
        self.needsBootstrap = needsBootstrap
        self.containerImage = containerImage
        self.optionalClusterNetwork = clusterNetwork
    }

}

/// Where a host stands with its site's Ceph cluster.
public typealias ObservedCephCluster = Strato_Agent_V1_ObservedCephCluster
extension Strato_Agent_V1_ObservedCephCluster {

    public init(
        clusterId: String, observedGeneration: Int64, phase: String? = nil, lastError: String? = nil,
        failedGeneration: Int64? = nil, hostname: String, address: String? = nil, network: String? = nil,
        orchestratorKey: String? = nil, controller: ObservedCephController? = nil
    ) {
        self.init()
        self.clusterID = clusterId
        self.observedGeneration = observedGeneration
        self.optionalPhase = phase
        self.optionalLastError = lastError
        self.optionalFailedGeneration = failedGeneration
        self.hostname = hostname
        self.optionalAddress = address
        self.optionalNetwork = network
        self.optionalOrchestratorKey = orchestratorKey
        self.optionalController = controller
    }

}

/// The cluster as its storage controller sees it.
public typealias ObservedCephController = Strato_Agent_V1_ObservedCephController
extension Strato_Agent_V1_ObservedCephController {

    public init(
        fsid: String, orchestratorKey: String, monEndpoints: [String], status: ObservedCephStatus? = nil
    ) {
        self.init()
        self.fsid = fsid
        self.orchestratorKey = orchestratorKey
        self.monEndpoints.values = monEndpoints
        self.optionalStatus = status
    }

}

public typealias CephHealthStatus = Strato_Agent_V1_CephHealthStatus
/// Ceph's own account of a cluster.
public typealias ObservedCephStatus = Strato_Agent_V1_ObservedCephStatus
/// One thing Ceph complains about.
public typealias CephHealthCheck = Strato_Agent_V1_CephHealthCheck
extension Strato_Agent_V1_CephHealthCheck {

    public init(code: String, severity: CephHealthStatus, summary: String) {
        self.init()
        self.code = code
        self.severity = severity
        self.summary = summary
    }

}
