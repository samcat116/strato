import Foundation

/// What a host does for the Ceph cluster that Strato runs at its site (STR-157,
/// ADR 0002).
public typealias DesiredCephCluster = Strato_Agent_V1_DesiredCephCluster
extension Strato_Agent_V1_DesiredCephCluster {

    public init(
        clusterId: UUID, fsid: UUID, generation: Int64, orchestratorKey: String? = nil,
        controller: DesiredCephController? = nil, isExcluded: Bool = false
    ) {
        self.init()
        self.clusterID = clusterId.uuidString
        self.fsid = fsid.uuidString
        self.generation = generation
        self.optionalOrchestratorKey = orchestratorKey
        self.optionalController = controller
        if isExcluded { self.isExcluded = true }
    }

}

/// The storage controller's part of a `DesiredCephCluster`.
public typealias DesiredCephController = Strato_Agent_V1_DesiredCephController
extension Strato_Agent_V1_DesiredCephController {

    public init(
        containerImage: String, clusterNetwork: String? = nil, needsBootstrap: Bool, hosts: [DesiredCephHost] = [],
        pool: DesiredCephPool? = nil, clients: [DesiredCephClient] = [], departures: [DesiredCephDeparture] = [],
        osdRemovals: [DesiredCephOsdRemoval] = [], upgrade: DesiredCephUpgrade? = nil,
        objectGateway: DesiredCephObjectGateway? = nil
    ) {
        self.init()
        self.needsBootstrap = needsBootstrap
        self.containerImage = containerImage
        self.optionalClusterNetwork = clusterNetwork
        self.hosts.values = hosts
        self.optionalPool = pool
        self.clients.values = clients
        self.departures.values = departures
        self.osdRemovals.values = osdRemovals
        self.optionalUpgrade = upgrade
        self.optionalObjectGateway = objectGateway
    }

}

/// The S3 gateway that a cluster runs (#1679).
public typealias DesiredCephObjectGateway = Strato_Agent_V1_DesiredCephObjectGateway
extension Strato_Agent_V1_DesiredCephObjectGateway {

    public init(
        revision: String, hostname: String, port: Int64, virtualAddress: String, certificateAndKey: String,
        accessKey: String, secretKey: String, erasureCode: DesiredCephErasureCode? = nil
    ) {
        self.init()
        self.revision = revision
        self.hostname = hostname
        self.port = port
        self.virtualAddress = virtualAddress
        self.certificateAndKey = certificateAndKey
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.optionalErasureCode = erasureCode
    }

}

/// How objects are split over a cluster's hosts.
public typealias DesiredCephErasureCode = Strato_Agent_V1_DesiredCephErasureCode
extension Strato_Agent_V1_DesiredCephErasureCode {

    public init(dataParts: Int64, codingParts: Int64) {
        self.init()
        self.dataParts = dataParts
        self.codingParts = codingParts
    }

}

/// A host that is to leave a cluster (STR-159).
public typealias DesiredCephDeparture = Strato_Agent_V1_DesiredCephDeparture
extension Strato_Agent_V1_DesiredCephDeparture {

    public init(hostname: String, isLost: Bool) {
        self.init()
        self.hostname = hostname
        self.isLost = isLost
    }

}

/// An OSD that is to go (STR-159).
public typealias DesiredCephOsdRemoval = Strato_Agent_V1_DesiredCephOsdRemoval
extension Strato_Agent_V1_DesiredCephOsdRemoval {

    public init(osdId: Int64, keepsId: Bool) {
        self.init()
        self.osdID = osdId
        self.keepsID = keepsId
    }

}

/// A request to move Ceph's daemons to another image (STR-159).
public typealias DesiredCephUpgrade = Strato_Agent_V1_DesiredCephUpgrade
extension Strato_Agent_V1_DesiredCephUpgrade {

    public init(image: String, attempt: Int64) {
        self.init()
        self.image = image
        self.attempt = attempt
    }

}

/// One host of a cluster.
public typealias DesiredCephHost = Strato_Agent_V1_DesiredCephHost
extension Strato_Agent_V1_DesiredCephHost {

    public init(hostname: String, address: String, network: String, runsMonitor: Bool, devicePaths: [String] = []) {
        self.init()
        self.hostname = hostname
        self.address = address
        self.network = network
        self.runsMonitor = runsMonitor
        self.devicePaths.values = devicePaths
    }

}

/// The pool that holds volumes.
public typealias DesiredCephPool = Strato_Agent_V1_DesiredCephPool
extension Strato_Agent_V1_DesiredCephPool {

    public init(name: String, replicaCount: Int64) {
        self.init()
        self.name = name
        self.replicaCount = replicaCount
    }

}

/// A project's identity in a cluster.
public typealias DesiredCephClient = Strato_Agent_V1_DesiredCephClient
extension Strato_Agent_V1_DesiredCephClient {

    /// Every identity that Strato makes starts like this, so that the storage
    /// controller can tell them from others.
    public static let namePrefix = "client.strato-"

    public init(name: String, namespace: String, key: String) {
        self.init()
        self.name = name
        self.namespace = namespace
        self.key = key
    }

    /// What the identity may do. `CephRBDStorageBackend` needs all of it, and it
    /// ends at the project's namespace.
    public static func capabilities(pool: String, namespace: String) -> [String: String] {
        let scoped = "profile rbd pool=\(pool) namespace=\(namespace)"
        return ["mon": "profile rbd", "mgr": scoped, "osd": scoped]
    }

    /// The identity with its capabilities in the form of a Ceph keyring.
    public static func keyring(name: String, key: String, pool: String, namespace: String) -> String {
        let capabilities = capabilities(pool: pool, namespace: namespace).sorted { $0.key < $1.key }
            .map { "\tcaps \($0.key) = \"\($0.value)\"\n" }
        return "[\(name)]\n\tkey = \(key)\n" + capabilities.joined()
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
        fsid: String, orchestratorKey: String, monEndpoints: [String], status: ObservedCephStatus? = nil,
        hosts: [ObservedCephHost] = [], osds: [ObservedCephOsd] = [], pool: ObservedCephPool? = nil,
        clients: [String] = [], version: String? = nil, upgrade: ObservedCephUpgrade? = nil,
        objectGateway: ObservedCephObjectGateway? = nil
    ) {
        self.init()
        self.fsid = fsid
        self.orchestratorKey = orchestratorKey
        self.monEndpoints.values = monEndpoints
        self.optionalStatus = status
        self.hosts.values = hosts
        self.osds.values = osds
        self.optionalPool = pool
        self.clients.values = clients
        self.optionalVersion = version
        self.optionalUpgrade = upgrade
        self.optionalObjectGateway = objectGateway
    }

}

/// How the S3 gateway of a cluster is.
public typealias ObservedCephObjectGateway = Strato_Agent_V1_ObservedCephObjectGateway
extension Strato_Agent_V1_ObservedCephObjectGateway {

    public init(revision: String, isRunning: Bool, hostnames: [String] = [], lastError: String? = nil) {
        self.init()
        self.revision = revision
        self.isRunning = isRunning
        self.hostnames.values = hostnames
        self.optionalLastError = lastError
    }

}

/// How far an upgrade of a cluster got.
public typealias ObservedCephUpgrade = Strato_Agent_V1_ObservedCephUpgrade
extension Strato_Agent_V1_ObservedCephUpgrade {

    public init(
        attempt: Int64, isDone: Bool, progress: String? = nil, message: String? = nil, error: String? = nil
    ) {
        self.init()
        self.attempt = attempt
        self.isDone = isDone
        self.optionalProgress = progress
        self.optionalMessage = message
        self.optionalError = error
    }

}

/// A host as Ceph's orchestrator sees it.
public typealias ObservedCephHost = Strato_Agent_V1_ObservedCephHost
extension Strato_Agent_V1_ObservedCephHost {

    public init(hostname: String, isEnrolled: Bool, issue: String? = nil, remainingDaemons: Int64? = nil) {
        self.init()
        self.hostname = hostname
        self.isEnrolled = isEnrolled
        self.optionalIssue = issue
        self.optionalRemainingDaemons = remainingDaemons
    }

}

/// One disk's daemon.
public typealias ObservedCephOsd = Strato_Agent_V1_ObservedCephOsd
extension Strato_Agent_V1_ObservedCephOsd {

    public init(
        id: Int64, hostname: String? = nil, devicePath: String? = nil, deviceId: String? = nil, isUp: Bool,
        isIn: Bool, capacityBytes: Int64, usedBytes: Int64, isDestroyed: Bool = false, remainingGroups: Int64? = nil
    ) {
        self.init()
        self.id = id
        self.optionalHostname = hostname
        self.optionalDevicePath = devicePath
        self.optionalDeviceID = deviceId
        self.isUp = isUp
        self.isIn = isIn
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
        if isDestroyed { self.isDestroyed = true }
        self.optionalRemainingGroups = remainingGroups
    }

}

/// How full the pool for volumes is.
public typealias ObservedCephPool = Strato_Agent_V1_ObservedCephPool
extension Strato_Agent_V1_ObservedCephPool {

    public init(name: String, storedBytes: Int64, availableBytes: Int64) {
        self.init()
        self.name = name
        self.storedBytes = storedBytes
        self.availableBytes = availableBytes
    }

}

/// An existing Ceph cluster that one agent of the site looks at (STR-158).
public typealias DesiredCephObserver = Strato_Agent_V1_DesiredCephObserver
extension Strato_Agent_V1_DesiredCephObserver {

    public init(clusterId: UUID, fsid: UUID, monEndpoints: [String], clientName: String, keyring: String) {
        self.init()
        self.clusterID = clusterId.uuidString
        self.fsid = fsid.uuidString
        self.monEndpoints.values = monEndpoints
        self.clientName = clientName
        self.keyring = keyring
    }

}

/// What a look at such a cluster showed.
public typealias ObservedCephObserver = Strato_Agent_V1_ObservedCephObserver
extension Strato_Agent_V1_ObservedCephObserver {

    public init(clusterId: String, status: ObservedCephStatus) {
        self.init()
        self.clusterID = clusterId
        self.status = status
    }

    public init(clusterId: String, lastError: String) {
        self.init()
        self.clusterID = clusterId
        self.lastError = lastError
    }

}

/// Data that a cluster is moving or copying.
public typealias ObservedCephRecovery = Strato_Agent_V1_ObservedCephRecovery
extension Strato_Agent_V1_ObservedCephRecovery {

    public init(totalCopies: Int64, missingCopies: Int64, misplacedCopies: Int64, bytesPerSecond: Int64) {
        self.init()
        self.totalCopies = totalCopies
        self.missingCopies = missingCopies
        self.misplacedCopies = misplacedCopies
        self.bytesPerSecond = bytesPerSecond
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
