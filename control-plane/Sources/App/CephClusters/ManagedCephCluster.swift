import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

struct CreateManagedCephClusterRequest: Content, ValidatedRequestBody {
    /// Strato picks a suitable host when this is left out.
    var storageControllerAgentId: UUID?
    /// A network of its own for the copies that OSDs send each other, in CIDR
    /// notation. Can't be changed later.
    var clusterNetwork: String?
    var containerImage: String?

    mutating func validate() throws {
        if let network = clusterNetwork { clusterNetwork = try Self.network(network) }
        if let image = containerImage { containerImage = try ManagedCephCluster.validatedImage(image) }
    }

    private static func network(_ text: String) throws -> String {
        if let cidr = IPv4CIDR(text) { return "\(cidr.networkAddress)/\(cidr.prefix)" }
        if let cidr = IPv6CIDR(text) { return "\(cidr.networkAddress)/\(cidr.prefix)" }
        throw Abort(.badRequest, reason: "clusterNetwork must be a network in CIDR notation, like 10.20.0.0/24")
    }
}

struct UpdateStorageControllerRequest: Content {
    let storageControllerAgentId: UUID
}

/// What `CephClusterResponse` adds for a cluster that Strato runs.
struct ManagedCephClusterResponse: Content {
    struct Controller: Content {
        let agentId: UUID
        let name: String
        let status: AgentStatus
    }

    struct Host: Content {
        let agentId: UUID
        let name: String
        let isStorageController: Bool
        let hostname: String?
        let address: String?
        /// Whether the cluster's orchestrator can log in there.
        let isAuthorized: Bool
        /// Why the host can't do its part. Nil when nothing is wrong.
        let issue: String?
        let observedAt: Date?
    }

    let conditions: ResourceConditions
    let containerImage: String
    let clusterNetwork: String?
    let bootstrappedAt: Date?
    let storageController: Controller?
    /// Why the storage controller can't do its job. Nil while it can.
    let storageControllerIssue: String?
    /// What the operator should know although nothing is broken.
    let notices: [String]
    let hosts: [Host]
}

/// The Ceph clusters that Strato creates and runs (STR-157, ADR 0002).
enum ManagedCephCluster {
    /// Pinned, because an image that moves would change the daemons' version
    /// whenever cephadm redeploys one.
    static let defaultImage = "quay.io/ceph/ceph:v20.2.6"
    /// Time for one change to the cluster. Creating it pulls an image of more
    /// than a gigabyte and starts several containers.
    static let convergenceBudget: TimeInterval = 60 * 60

    static func validatedImage(_ text: String) throws -> String {
        // It becomes an argument of cephadm on the host.
        guard text.count <= 255, text.wholeMatch(of: /[a-z0-9][A-Za-z0-9._:\/@\-]*[A-Za-z0-9]/) != nil,
            text.contains(":")
        else {
            throw Abort(
                .badRequest,
                reason: "containerImage must name an image with its tag or digest, like \(defaultImage)")
        }
        return text
    }

    // MARK: Changing

    static func create(
        _ request: CreateManagedCephClusterRequest, at site: Site, on db: any Database
    ) async throws -> CephCluster {
        let siteID = try site.requireID()
        guard try await CephCluster.query(on: db).filter(\.$site.$id == siteID).first() == nil else {
            throw Abort(.conflict, reason: "This site already has a Ceph cluster")
        }
        let instant = try await ClusterClock.read(on: db)
        let controller = try StorageControllerAuthority.choose(
            request.storageControllerAgentId,
            from: try await StorageControllerAuthority.candidates(at: site, instant: instant, on: db), site: site)
        let cluster = CephCluster(
            // Chosen here, so that a bootstrap that runs again can't make a
            // second cluster that nobody knows of.
            siteID: siteID, fsid: UUID().uuidString.lowercased(), managed: true, monEndpoints: [],
            clientName: "client.admin", keyringSecretRef: nil)
        cluster.$storageControllerAgent.id = controller.agentID
        cluster.containerImage = request.containerImage ?? defaultImage
        cluster.clusterNetwork = request.clusterNetwork
        cluster.convergenceDeadline = instant.date.addingTimeInterval(convergenceBudget)
        try await cluster.save(on: db)
        return cluster
    }

    /// Hands the cluster to another host. `cluster` must be locked.
    static func setController(_ agentID: UUID, of cluster: CephCluster, on db: any Database) async throws {
        guard cluster.$storageControllerAgent.id != agentID else { return }
        let site = try await cluster.$site.get(on: db)
        let instant = try await ClusterClock.read(on: db)
        _ = try StorageControllerAuthority.choose(
            agentID, from: try await StorageControllerAuthority.candidates(at: site, instant: instant, on: db),
            site: site)
        guard cluster.bootstrappedAt == nil else {
            throw Abort(
                .conflict,
                reason: "Only the host that created the cluster has its admin keyring, so no other can take over yet")
        }
        // The first host may have got further than it could report. A new
        // identity keeps that attempt from being taken for this cluster.
        cluster.fsid = UUID().uuidString.lowercased()
        cluster.$storageControllerAgent.id = agentID
        cluster.convergencePhase = nil
        advance(cluster, at: instant)
        try await cluster.save(on: db)
    }

    /// Marks `cluster` as changed, so that its storage controller carries the
    /// change out. The caller saves it.
    static func advance(_ cluster: CephCluster, at instant: ClusterInstant) {
        cluster.generation += 1
        cluster.convergenceDeadline = instant.date.addingTimeInterval(convergenceBudget)
    }

    /// Refuses to let go of an agent whose host the cluster depends on.
    static func requireNotController(_ agent: Agent, before action: String, on db: any Database) async throws {
        let clusters = try await CephCluster.query(on: db)
            .filter(\.$storageControllerAgent.$id == agent.requireID()).count()
        guard clusters == 0 else {
            throw Abort(
                .conflict,
                reason: "Agent '\(agent.name)' is the storage controller of its site's Ceph cluster. Name another "
                    + "one, or remove the cluster, before \(action)")
        }
    }

    // MARK: Desired state

    /// What `agent` is to do for its site's managed cluster. Nil without one.
    static func desired(for agent: Agent, on db: any Database) async throws -> DesiredCephCluster? {
        let siteID = agent.$site.id
        let agentID = try agent.requireID()
        guard
            let cluster = try await CephCluster.query(on: db)
                .filter(\.$site.$id == siteID).filter(\.$managed == true).first(),
            try await StorageControllerAuthority.supportingAgents(siteID: siteID, on: db).contains(agentID)
        else { return nil }
        guard let fsid = UUID(uuidString: cluster.fsid), let image = cluster.containerImage else {
            throw Abort(.internalServerError, reason: "The managed Ceph cluster of site \(siteID) is incomplete")
        }
        return DesiredCephCluster(
            clusterId: try cluster.requireID(), fsid: fsid, generation: cluster.generation,
            orchestratorKey: cluster.orchestratorKey,
            controller: cluster.$storageControllerAgent.id == agentID
                ? DesiredCephController(
                    containerImage: image, clusterNetwork: cluster.clusterNetwork,
                    needsBootstrap: cluster.bootstrappedAt == nil) : nil)
    }

    // MARK: Observed state

    /// Records what `agent` reports. Returns whether the site's other agents
    /// have something new to do.
    static func record(
        _ report: ObservedCephCluster, from agent: Agent, at instant: ClusterInstant, on db: any Database
    ) async throws -> Bool {
        let agentID = try agent.requireID()
        return try await db.transaction { db in
            guard let clusterID = UUID(uuidString: report.clusterID),
                let cluster = try await locked(clusterID, on: db),
                cluster.managed, cluster.$site.id == agent.$site.id
                // A cluster that was removed, or a host that left the site.
            else { return false }
            try await recordHost(report, clusterID: clusterID, agentID: agentID, at: instant, on: db)
            guard cluster.$storageControllerAgent.id == agentID else { return false }

            let knownKey = cluster.orchestratorKey
            // An attempt that was given up may still be reported for a moment.
            if let controller = report.optionalController, controller.fsid.lowercased() == cluster.fsid {
                if cluster.bootstrappedAt == nil { cluster.bootstrappedAt = instant.date }
                cluster.orchestratorKey = controller.orchestratorKey
                cluster.monEndpoints = controller.monEndpoints.values
                if let status = controller.optionalStatus { cluster.record(status, at: instant.date) }
            }
            recordConvergence(report, of: cluster, at: instant)
            try await cluster.save(on: db)
            return cluster.orchestratorKey != knownKey
        }
    }

    private static func recordHost(
        _ report: ObservedCephCluster, clusterID: UUID, agentID: UUID, at instant: ClusterInstant, on db: any Database
    ) async throws {
        let host =
            try await CephClusterHostRecord.query(on: db)
            .filter(\.$cluster.$id == clusterID).filter(\.$agent.$id == agentID).first()
            ?? CephClusterHostRecord(clusterID: clusterID, agentID: agentID)
        host.hostname = report.hostname
        host.address = report.optionalAddress
        host.network = report.optionalNetwork
        host.orchestratorKey = report.optionalOrchestratorKey
        host.lastError = report.optionalLastError
        host.observedAt = instant.date
        try await host.save(on: db)
    }

    private static func recordConvergence(
        _ report: ObservedCephCluster, of cluster: CephCluster, at instant: ClusterInstant
    ) {
        // Never ahead of what was asked, even if the database was restored from
        // an older backup.
        cluster.observedGeneration = min(report.observedGeneration, cluster.generation)
        // A timeout stands until the controller says how it went.
        if report.optionalLastError == nil, cluster.observedGeneration < cluster.generation,
            cluster.failedGeneration == cluster.generation
        {
            cluster.convergencePhase = report.optionalPhase
            return
        }
        let error = cluster.lastError
        _ = cluster.recordConvergence(
            phase: report.optionalPhase, lastError: report.optionalLastError,
            failedGeneration: report.optionalFailedGeneration)
        if cluster.lastError == nil {
            cluster.lastErrorAt = nil
        } else if cluster.lastError != error {
            cluster.lastErrorAt = instant.date
        }
        if cluster.observedGeneration == cluster.generation { cluster.convergenceDeadline = nil }
    }

    static func locked(_ clusterID: UUID, on db: any Database) async throws -> CephCluster? {
        guard let sql = db as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("SELECT id FROM ceph_clusters WHERE id = \(bind: clusterID) FOR UPDATE").run()
        return try await CephCluster.find(clusterID, on: db)
    }

    // MARK: Response

    static func response(for cluster: CephCluster, on db: any Database) async throws -> CephClusterResponse {
        let instant = try await ClusterClock.read(on: db)
        guard cluster.managed else { return CephClusterResponse(from: cluster, at: instant.date) }
        let site = try await cluster.$site.get(on: db)
        let candidates = try await StorageControllerAuthority.candidates(at: site, instant: instant, on: db)
        let records = Dictionary(
            uniqueKeysWithValues: try await CephClusterHostRecord.query(on: db)
                .filter(\.$cluster.$id == cluster.requireID()).all().map { ($0.$agent.id, $0) })
        let controller = try await cluster.$storageControllerAgent.get(on: db)
        let hosts = candidates.map { candidate in
            let record = records[candidate.agentID]
            return ManagedCephClusterResponse.Host(
                agentId: candidate.agentID, name: candidate.name,
                isStorageController: candidate.agentID == controller?.id, hostname: record?.hostname,
                address: record?.address,
                isAuthorized: cluster.orchestratorKey != nil && record?.orchestratorKey == cluster.orchestratorKey,
                issue: record?.lastError ?? candidate.problem.map { "The host \($0)" }, observedAt: record?.observedAt)
        }.sorted { $0.name < $1.name }
        return CephClusterResponse(
            from: cluster,
            management: ManagedCephClusterResponse(
                conditions: cluster.conditions, containerImage: cluster.containerImage ?? defaultImage,
                clusterNetwork: cluster.clusterNetwork, bootstrappedAt: cluster.bootstrappedAt,
                storageController: try controller.map {
                    .init(agentId: try $0.requireID(), name: $0.name, status: $0.statusBasedOnHeartbeat(at: instant))
                },
                storageControllerIssue: StorageControllerAuthority.issue(
                    cluster: cluster, controller: controller, at: instant),
                notices: notices(for: cluster), hosts: hosts),
            at: instant.date)
    }

    private static func notices(for cluster: CephCluster) -> [String] {
        guard cluster.statusDetails?.monCount == 1 else { return [] }
        return ["The cluster has one monitor, so it stops when that host does"]
    }
}
