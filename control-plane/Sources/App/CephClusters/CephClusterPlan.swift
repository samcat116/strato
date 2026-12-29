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

    /// A host that is leaving.
    struct Departure: Codable, Equatable, Sendable {
        let agentID: UUID
        let hostname: String
        let isLost: Bool
    }

    /// An OSD that is leaving, while its host stays.
    struct Removal: Codable, Equatable, Sendable {
        let osdID: Int
        /// Whether the next disk of the host gets its number.
        let keepsID: Bool
    }

    struct Upgrade: Codable, Equatable, Sendable {
        let image: String
        /// Tells one request from the next.
        let attempt: Int64
    }

    /// The site's S3 gateway.
    struct ObjectGateway: Codable, Equatable, Sendable {
        let id: UUID
        /// The generation of its settings, which the plan leaves out.
        let revision: Int64

        /// What the storage controller's reports repeat. A later gateway starts with
        /// the same revisions, so it names the gateway too.
        var reportedRevision: String { "\(id)/\(revision)" }
    }

    /// The one pool that holds the volumes of every project, each in a namespace
    /// of its own.
    static let poolName = "strato"
    /// Every copy goes to another host. With three, one host can fail and Ceph
    /// still takes writes.
    static let defaultReplicaCount = 3
    /// One is for a site that has too few hosts, and can become three later. Two
    /// aren't offered: Ceph takes writes while one of them is away, and then can
    /// lose what only the other one had.
    static let replicaCounts: Set = [1, defaultReplicaCount]
    static let monitorCount = 3

    /// How many copies of everything Ceph keeps.
    var replicaCount = Self.defaultReplicaCount
    /// The cluster's generation that asked for more copies. Ceph has made all of
    /// them once the storage controller is done with it.
    var copiesRaisedAt: Int64?
    var hosts: [Host] = []
    var hasPool = false
    var clients: [Client] = []
    var departures: [Departure] = []
    var removals: [Removal] = []
    var upgrade: Upgrade?
    var objectGateway: ObjectGateway?
    /// How objects are kept, since there first was a gateway. Their pool stays when
    /// it is removed.
    var objectLayout: ObjectStorageDataLayout?

    /// On how many hosts Ceph needs disks for everything it keeps.
    var hostCount: Int { max(replicaCount, objectLayout?.hostCount ?? 0) }

    /// A host that could belong to the cluster.
    struct Member {
        let agentID: UUID
        let name: String
        let hostname: String
        let address: String
        let network: String
        /// Whether it can take a new role right now.
        let isReady: Bool
        /// Whether Ceph already knows it, such as one that was leaving and is to
        /// stay after all.
        var isEnrolled = false
        let devicePaths: [String]
        /// Those of them that Ceph already uses.
        var usedPaths: Set<String> = []
    }

    /// The plan that follows from the hosts and projects there are now.
    ///
    /// A host is in it once root there accepts the orchestrator's key, and stays
    /// when it is offline: whatever runs on it is still part of the cluster.
    ///
    /// - Parameter canGrow: Whether new hosts and disks may join.
    func updated(
        with members: [Member], controllerID: UUID?, clients: [Client], canGrow: Bool = true
    ) -> CephClusterPlan {
        let known = Dictionary(uniqueKeysWithValues: hosts.map { ($0.agentID, $0) })
        var next = self
        next.hosts = []
        next.clients = clients.sorted { $0.name < $1.name }

        // Ceph knows hosts by their names, so of two with one name only the first
        // can join.
        var names: Set<String> = []
        let ordered = members.sorted {
            (known[$0.agentID] == nil ? 1 : 0, $0.name) < (known[$1.agentID] == nil ? 1 : 0, $1.name)
        }
        for member in ordered
        where known[member.agentID] != nil || member.isEnrolled || (member.isReady && canGrow) {
            let current = member.usedPaths.union(known[member.agentID]?.devicePaths ?? [])
            guard names.insert(member.hostname).inserted else { continue }
            next.hosts.append(
                Host(
                    agentID: member.agentID, hostname: member.hostname, address: member.address,
                    network: member.network, runsMonitor: false,
                    devicePaths: member.devicePaths.filter { canGrow || current.contains($0) }.sorted()))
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

        if next.hosts.count(where: { !$0.devicePaths.isEmpty }) >= replicaCount { next.hasPool = true }
        return next
    }

    /// The OSDs that go, on their own or with their hosts.
    func leavingOSDs(in contents: CephClusterContents) -> Set<Int> {
        let agents = Set(departures.map(\.agentID))
        return Set(removals.map(\.osdID))
            .union(contents.osds.filter { osd in osd.agentID.map(agents.contains) == true }.map(\.id))
    }
}

extension CephClusterPlan {
    /// Also reads a plan from before hosts and disks could leave, and before there
    /// was a choice of copies.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        replicaCount =
            try container.decodeIfPresent(Int.self, forKey: .replicaCount) ?? Self.defaultReplicaCount
        copiesRaisedAt = try container.decodeIfPresent(Int64.self, forKey: .copiesRaisedAt)
        hosts = try container.decode([Host].self, forKey: .hosts)
        hasPool = try container.decode(Bool.self, forKey: .hasPool)
        clients = try container.decode([Client].self, forKey: .clients)
        departures = try container.decodeIfPresent([Departure].self, forKey: .departures) ?? []
        removals = try container.decodeIfPresent([Removal].self, forKey: .removals) ?? []
        upgrade = try container.decodeIfPresent(Upgrade.self, forKey: .upgrade)
        objectGateway = try container.decodeIfPresent(ObjectGateway.self, forKey: .objectGateway)
        objectLayout = try container.decodeIfPresent(ObjectStorageDataLayout.self, forKey: .objectLayout)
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
        let members = records.filter { $0.departure == nil }.compactMap { record -> CephClusterPlan.Member? in
            guard let agent = agents[record.$agent.id], let address = record.address, let network = record.network,
                record.orchestratorKey == key || record.isEnrolled || known.contains(record.$agent.id)
            else { return nil }
            let disks = devices[record.$agent.id] ?? []
            return CephClusterPlan.Member(
                agentID: record.$agent.id, name: agent.name, hostname: record.hostname, address: address,
                network: network,
                isReady: record.orchestratorKey == key && record.lastError == nil
                    && StorageControllerAuthority.problem(with: agent, isSupported: true, at: instant) == nil,
                isEnrolled: record.isEnrolled, devicePaths: disks.compactMap(\.stablePath),
                usedPaths: Set(disks.filter { $0.osdId != nil }.compactMap(\.stablePath)))
        }
        let clients = try await CephProjectAccess.query(on: db).filter(\.$cluster.$id == clusterID).all().map {
            CephClusterPlan.Client(
                name: $0.clientName, namespace: Self.namespace(of: $0.$project.id), secretID: $0.$keyringSecret.id)
        }
        let site = try await cluster.$site.get(on: db)
        var next = current.updated(
            with: members, controllerID: cluster.$storageControllerAgent.id, clients: clients,
            canGrow: site.status == .active)
        next.departures = records.compactMap { record -> CephClusterPlan.Departure? in
            guard let departure = record.departure, record.isEnrolled else { return nil }
            return CephClusterPlan.Departure(
                agentID: record.$agent.id, hostname: record.hostname, isLost: departure == .lost)
        }.sorted { $0.hostname < $1.hostname }
        if let contents = cluster.contents {
            let leaving = Set(next.departures.map(\.agentID))
            next.removals.removeAll { removal in
                guard let osd = contents.osds.first(where: { $0.id == removal.osdID }) else { return true }
                return (removal.keepsID && osd.isDestroyed == true) || osd.agentID.map(leaving.contains) == true
            }
            if let upgrade = next.upgrade, let observed = contents.upgrade, observed.isDone,
                observed.attempt == upgrade.attempt
            {
                cluster.containerImage = upgrade.image
                next.upgrade = nil
            }
        }
        let gateway = try await ManagedObjectStorageGateway.gateway(of: cluster, on: db)
        next.objectGateway = try gateway.map { .init(id: try $0.requireID(), revision: $0.generation) }
        next.objectLayout = gateway?.dataLayout ?? next.objectLayout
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
