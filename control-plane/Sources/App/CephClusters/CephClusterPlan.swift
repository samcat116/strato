import Fluent
import Foundation
import StratoShared
import Vapor

/// What a managed cluster is to be made of (STR-158). It is kept as it was last
/// sent, so that a change of it, and nothing else, gives the cluster a new
/// generation.
struct CephClusterPlan: Codable, Equatable, Sendable {
    struct Host: Codable, Equatable, Sendable {
        let agentID: UUID
        var hostname: String
        var address: String
        var network: String
        var runsMonitor: Bool
        /// The disks to give to Ceph, by paths that follow the hardware.
        var devicePaths: [String]
    }

    struct Client: Codable, Equatable, Sendable {
        let name: String
        let namespace: String
        let secretID: UUID
    }

    /// The one pool that holds the volumes of every project, each in a namespace
    /// of its own.
    static let poolName = "strato"
    /// Every copy goes to another host. With three, one host can fail and Ceph
    /// still takes writes.
    static let replicaCount = 3
    static let monitorCount = 3

    var hosts: [Host] = []
    var hasPool = false
    var clients: [Client] = []

    /// A host that could belong to the cluster.
    struct Member {
        let agentID: UUID
        let name: String
        let hostname: String
        let address: String
        let network: String
        /// Whether it can take a new role right now.
        let isReady: Bool
        let devicePaths: [String]
    }

    /// The plan that follows from the hosts and projects there are now.
    ///
    /// A host is in it once root there accepts the orchestrator's key, and stays
    /// when it is offline: whatever runs on it is still part of the cluster.
    func updated(with members: [Member], controllerID: UUID?, clients: [Client]) -> CephClusterPlan {
        let known = Dictionary(uniqueKeysWithValues: hosts.map { ($0.agentID, $0) })
        var next = CephClusterPlan(hasPool: hasPool, clients: clients.sorted { $0.name < $1.name })

        // Ceph knows hosts by their names, so of two with one name only the first
        // can join.
        var names: Set<String> = []
        let ordered = members.sorted {
            (known[$0.agentID] == nil ? 1 : 0, $0.name) < (known[$1.agentID] == nil ? 1 : 0, $1.name)
        }
        for member in ordered where known[member.agentID] != nil || member.isReady {
            guard names.insert(member.hostname).inserted else { continue }
            next.hosts.append(
                Host(
                    agentID: member.agentID, hostname: member.hostname, address: member.address,
                    network: member.network, runsMonitor: false, devicePaths: member.devicePaths.sorted()))
        }

        // Monitors stay where they are. The controller has the first one.
        let ready = Set(members.filter(\.isReady).map(\.agentID))
        func rank(_ host: Host) -> Int {
            if host.agentID == controllerID { return 0 }
            if known[host.agentID]?.runsMonitor == true { return 1 }
            return ready.contains(host.agentID) ? 2 : 3
        }
        let wanted = next.hosts.count >= Self.monitorCount ? Self.monitorCount : 1
        let chosen = Set(
            next.hosts.sorted { (rank($0), $0.hostname) < (rank($1), $1.hostname) }.prefix(wanted).map(\.agentID))
        for index in next.hosts.indices { next.hosts[index].runsMonitor = chosen.contains(next.hosts[index].agentID) }
        next.hosts.sort { $0.hostname < $1.hostname }

        if next.hosts.count(where: { !$0.devicePaths.isEmpty }) >= Self.replicaCount { next.hasPool = true }
        return next
    }
}

extension ManagedCephCluster {
    /// Brings the plan of `cluster` up to date. Returns whether it changed, which
    /// gives the cluster a new generation. `cluster` must be locked, and the
    /// caller saves it.
    static func replan(_ cluster: CephCluster, at instant: ClusterInstant, on db: any Database) async throws -> Bool {
        // Nobody can log in anywhere before the cluster has a key.
        guard let key = cluster.orchestratorKey else { return false }
        let clusterID = try cluster.requireID()
        let current = cluster.plan ?? CephClusterPlan()
        let known = Set(current.hosts.map(\.agentID))
        let records = try await CephClusterHostRecord.query(on: db).filter(\.$cluster.$id == clusterID).all()
        let agents = Dictionary(
            uniqueKeysWithValues: try await Agent.query(on: db)
                .filter(\.$site.$id == cluster.$site.id).all().map { (try $0.requireID(), $0) })
        let devices = Dictionary(
            grouping: try await StorageDevice.query(on: db)
                .filter(\.$agent.$id ~~ Array(agents.keys)).filter(\.$role == .osd).filter(\.$present == true).all(),
            by: \.$agent.id)
        let members = records.compactMap { record -> CephClusterPlan.Member? in
            guard let agent = agents[record.$agent.id], let address = record.address, let network = record.network,
                record.orchestratorKey == key || known.contains(record.$agent.id)
            else { return nil }
            return CephClusterPlan.Member(
                agentID: record.$agent.id, name: agent.name, hostname: record.hostname, address: address,
                network: network,
                isReady: record.orchestratorKey == key && record.lastError == nil
                    && StorageControllerAuthority.problem(with: agent, isSupported: true, at: instant) == nil,
                devicePaths: (devices[record.$agent.id] ?? []).compactMap(\.stablePath))
        }
        let clients = try await CephProjectAccess.query(on: db).filter(\.$cluster.$id == clusterID).all().map {
            CephClusterPlan.Client(
                name: $0.clientName, namespace: Self.namespace(of: $0.$project.id), secretID: $0.$keyringSecret.id)
        }
        let next = current.updated(
            with: members, controllerID: cluster.$storageControllerAgent.id, clients: clients)
        guard next != current else { return false }
        cluster.plan = next
        advance(cluster, at: instant)
        return true
    }

    /// The managed cluster of a site, locked until the transaction ends.
    static func locked(at siteID: UUID, on db: any Database) async throws -> CephCluster? {
        let clusterID = try await CephCluster.query(on: db)
            .filter(\.$site.$id == siteID).filter(\.$managed == true).first()?.requireID()
        guard let clusterID else { return nil }
        return try await locked(clusterID, on: db)
    }

    /// Replans the managed cluster of a site after something it depends on
    /// changed. Returns whether agents have something new to do.
    static func replan(siteID: UUID, on db: any Database) async throws -> Bool {
        try await db.transaction { db in
            guard let cluster = try await locked(at: siteID, on: db),
                try await replan(cluster, at: try await ClusterClock.read(on: db), on: db)
            else { return false }
            try await cluster.save(on: db)
            return true
        }
    }

    /// The name of an identity for a project. Each access gets another one, so that
    /// a report about an earlier identity is never taken for the present one.
    static func newClientName() -> String { DesiredCephClient.namePrefix + UUID().uuidString.lowercased() }

    static func namespace(of projectID: UUID) -> String { projectID.uuidString.lowercased() }
}
