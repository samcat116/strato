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
    /// How many copies of everything the cluster keeps: three, or one while the
    /// site has too few hosts. Three when this is left out.
    var replicaCount: Int?

    mutating func validate() throws {
        if let count = replicaCount { try ManagedCephCluster.validateReplicaCount(count) }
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
        let isOnline: Bool
        let isStorageController: Bool
        /// Whether Ceph can use the host.
        let isMember: Bool
        let runsMonitor: Bool
        let disks: [Disk]
        let hostname: String?
        let address: String?
        /// Whether the cluster's orchestrator can log in there.
        let isAuthorized: Bool
        /// Set after an operator took the host out, until it is let in again.
        let departure: Departure?
        /// Why the host can't do its part. Nil when nothing is wrong.
        let issue: String?
        let observedAt: Date?
    }

    struct Departure: Content {
        /// Whether the host was given up instead of emptied.
        let isLost: Bool
        /// Whether Ceph no longer uses the host.
        let isDone: Bool
        /// How many of Ceph's daemons are still there, disks included.
        let remainingDaemons: Int?
    }

    /// A disk that was marked for Ceph, or that already belongs to it.
    struct Disk: Content {
        enum State: String, Codable, Sendable {
            /// Ceph hasn't taken it yet.
            case waiting
            case up
            case down
            /// The daemon may run, but Ceph keeps no data on it.
            case out
            /// Ceph moves its data to other disks, and then erases it.
            case leaving
            /// The disk is gone, and the next one of the host gets its number.
            case replaceable
        }

        /// Nil when Strato can't tell which of the host's disks it is.
        let deviceId: UUID?
        let devicePath: String?
        let model: String?
        let sizeBytes: Int64
        let osdId: Int?
        let state: State
        let usedBytes: Int64?
        /// How many placement groups Ceph still has to move off a disk that is
        /// leaving.
        let remainingGroups: Int?
        /// Why Ceph can't take it.
        let issue: String?
    }

    /// The pool that holds the volumes of all projects.
    struct Pool: Content {
        let name: String
        let replicaCount: Int
        /// What volumes hold, without the copies.
        let storedBytes: Int64
        /// How much more they can hold before the first disk is full.
        let availableBytes: Int64
    }

    /// A change of Ceph's version.
    struct Upgrade: Content {
        let containerImage: String
        /// In Ceph's words, such as "3/9 daemons upgraded".
        let progress: String?
        let message: String?
        /// Why it stopped. Asking for the same image again makes it go on.
        let error: String?
    }

    let conditions: ResourceConditions
    let containerImage: String
    /// How many copies of everything Ceph is to keep, also before there is a pool.
    let replicaCount: Int
    /// What the daemons really run. Several during an upgrade.
    let version: String?
    let upgrade: Upgrade?
    let clusterNetwork: String?
    let bootstrappedAt: Date?
    let storageController: Controller?
    /// Why the storage controller can't do its job. Nil while it can.
    let storageControllerIssue: String?
    /// What the operator should know although nothing is broken.
    let notices: [String]
    let hosts: [Host]
    /// Absent until enough hosts have disks. Projects can't use the cluster
    /// before that.
    let pool: Pool?
    /// How the cluster keeps objects, for good. Nil until it first has an S3
    /// gateway, and stays when that is removed.
    let objectDataLayout: ObjectStorageDataLayout?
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

    static func validateReplicaCount(_ count: Int) throws {
        guard CephClusterPlan.replicaCounts.contains(count) else {
            throw Abort(.badRequest, reason: "replicaCount must be 1 or \(CephClusterPlan.defaultReplicaCount)")
        }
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
        cluster.plan = CephClusterPlan(replicaCount: request.replicaCount ?? CephClusterPlan.defaultReplicaCount)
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
        if cluster.bootstrappedAt != nil {
            // Ceph gives these hosts its admin keyring.
            guard cluster.plan?.hosts.contains(where: { $0.agentID == agentID && $0.runsMonitor }) == true,
                try await CephClusterHostRecord.query(on: db)
                    .filter(\.$cluster.$id == cluster.requireID()).filter(\.$agent.$id == agentID)
                    .filter(\.$isEnrolled == true).count() > 0
            else {
                throw Abort(
                    .conflict,
                    reason: "Only a host that runs one of the cluster's monitors can take over as storage controller")
            }
            // An agent that doesn't know the gateway would neither change it nor
            // take it down. The layout outlasts a removed gateway, whose services
            // may still have to go.
            if cluster.plan?.objectLayout != nil,
                try await !ManagedObjectStorageGateway.canRunGateway(cluster, controllerID: agentID, on: db)
            {
                throw Abort(
                    .conflict,
                    reason: "The agent of this host is too old to look after the cluster's S3 gateway. Update it")
            }
            cluster.$storageControllerAgent.id = agentID
            cluster.convergencePhase = nil
            advance(cluster, at: instant)
            return try await cluster.save(on: db)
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

    /// Refuses to forget a cluster that still knows identities of projects whose
    /// access was removed: they would work for good. Without a storage controller
    /// that can take them away, waiting is of no use.
    static func requireNoAccessRemoval(in cluster: CephCluster, on db: any Database) async throws {
        guard cluster.contents?.clients.isEmpty == false, cluster.lastError == nil,
            let agent = try await cluster.$storageControllerAgent.get(on: db),
            StorageControllerAuthority.problem(
                with: agent, isSupported: true, at: try await ClusterClock.read(on: db)) == nil
        else { return }
        throw Abort(
            .conflict,
            reason: "Ceph is still removing the credentials of projects that lost their access. Try again in a minute")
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
    static func desired(
        for agent: Agent, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> DesiredCephCluster? {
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
        var controller: DesiredCephController?
        if cluster.$storageControllerAgent.id == agentID {
            let plan = cluster.plan ?? CephClusterPlan()
            controller = DesiredCephController(
                containerImage: image, clusterNetwork: cluster.clusterNetwork,
                needsBootstrap: cluster.bootstrappedAt == nil,
                hosts: plan.hosts.map {
                    DesiredCephHost(
                        hostname: $0.hostname, address: $0.address, network: $0.network, runsMonitor: $0.runsMonitor,
                        devicePaths: $0.devicePaths)
                },
                pool: plan.hasPool
                    ? DesiredCephPool(
                        name: CephClusterPlan.poolName, replicaCount: Int64(plan.replicaCount)) : nil,
                clients: try await clients(of: plan, secrets: secrets, on: db),
                departures: plan.departures.map { DesiredCephDeparture(hostname: $0.hostname, isLost: $0.isLost) },
                osdRemovals: plan.removals.map { DesiredCephOsdRemoval(osdId: Int64($0.osdID), keepsId: $0.keepsID) },
                upgrade: plan.upgrade.map { DesiredCephUpgrade(image: $0.image, attempt: $0.attempt) },
                objectGateway: try await ManagedObjectStorageGateway.desired(for: cluster, secrets: secrets, on: db))
        }
        let record = try await CephClusterHostRecord.query(on: db)
            .filter(\.$cluster.$id == cluster.requireID()).filter(\.$agent.$id == agentID).first()
        // The orchestrator has to get in until the host is out.
        let isExcluded = record.map { $0.departure != nil && !$0.isEnrolled } ?? false
        return DesiredCephCluster(
            clusterId: try cluster.requireID(), fsid: fsid, generation: cluster.generation,
            orchestratorKey: isExcluded ? nil : cluster.orchestratorKey, controller: controller,
            isExcluded: isExcluded)
    }

    /// Fails when a key can't be read: an identity that is left out would lose
    /// its access.
    private static func clients(
        of plan: CephClusterPlan, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> [DesiredCephClient] {
        guard !plan.clients.isEmpty else { return [] }
        let stored = Dictionary(
            uniqueKeysWithValues: try await StoredSecret.query(on: db)
                .filter(\.$id ~~ plan.clients.map(\.secretID)).all().map { (try $0.requireID(), $0) })
        return try plan.clients.map { client in
            guard let secret = stored[client.secretID],
                let key = CephxKey(keyring: try secrets.decrypt(secret.encryptedValue))
            else {
                throw Abort(.internalServerError, reason: "The Ceph key of \(client.name) is missing or unreadable")
            }
            return DesiredCephClient(name: client.name, namespace: client.namespace, key: key.text)
        }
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
            guard cluster.$storageControllerAgent.id == agentID else {
                // It may be ready to join now.
                let isChanged = try await replan(cluster, at: instant, on: db)
                if isChanged { try await cluster.save(on: db) }
                return isChanged
            }

            var isDeployed = false
            // An attempt that was given up may still be reported for a moment.
            if let controller = report.optionalController, controller.fsid.lowercased() == cluster.fsid {
                if cluster.bootstrappedAt == nil { cluster.bootstrappedAt = instant.date }
                cluster.orchestratorKey = controller.orchestratorKey
                cluster.monEndpoints = controller.monEndpoints.values
                if let status = controller.optionalStatus { cluster.record(status, at: instant.date) }
                try await record(controller, of: cluster, on: db)
                if let gateway = controller.optionalObjectGateway {
                    isDeployed = try await ManagedObjectStorageGateway.record(gateway, of: cluster, at: instant, on: db)
                }
            }
            recordConvergence(report, of: cluster, at: instant)
            // Also when the key is new: the controller's own host then joins.
            let isChanged = try await replan(cluster, at: instant, on: db)
            try await cluster.save(on: db)
            return isChanged || isDeployed
        }
    }

    /// Records which hosts and disks the cluster has.
    private static func record(
        _ controller: ObservedCephController, of cluster: CephCluster, on db: any Database
    ) async throws {
        let observed = Dictionary(controller.hosts.values.map { ($0.hostname, $0) }) { first, _ in first }
        let records = try await CephClusterHostRecord.query(on: db)
            .filter(\.$cluster.$id == cluster.requireID()).all()
        for record in records {
            let host = observed[record.hostname]
            let isEnrolled = host?.isEnrolled ?? false
            if record.departure != nil, record.isEnrolled, !isEnrolled {
                // Should the host come back, somebody decides anew about its disks.
                try await StorageDevice.query(on: db).filter(\.$agent.$id == record.$agent.id)
                    .filter(\.$role == .osd).set(\.$role, to: .unassigned).update()
            }
            record.isEnrolled = isEnrolled
            record.orchestratorIssue = host?.optionalIssue
            if record.hasChanges { try await record.save(on: db) }
        }

        let agentIDs = Dictionary(records.map { ($0.hostname, $0.$agent.id) }) { first, _ in first }
        cluster.contents = CephClusterContents(
            osds: controller.osds.values.map { osd in
                CephClusterContents.OSD(
                    id: Int(osd.id), agentID: osd.optionalHostname.flatMap { agentIDs[$0] },
                    hostname: osd.optionalHostname, devicePath: osd.optionalDevicePath, isUp: osd.isUp, isIn: osd.isIn,
                    capacityBytes: osd.capacityBytes, usedBytes: osd.usedBytes, isDestroyed: osd.isDestroyed,
                    remainingGroups: osd.optionalRemainingGroups.map(Int.init))
            },
            pool: controller.optionalPool.map {
                CephClusterContents.Pool(name: $0.name, storedBytes: $0.storedBytes, availableBytes: $0.availableBytes)
            }, clients: controller.clients.values,
            remainingDaemons: observed.compactMapValues { $0.optionalRemainingDaemons.map(Int.init) },
            version: controller.optionalVersion,
            upgrade: controller.optionalUpgrade.map {
                CephClusterContents.Upgrade(
                    attempt: $0.attempt, isDone: $0.isDone, progress: $0.optionalProgress,
                    message: $0.optionalMessage, error: $0.optionalError)
            },
            // One about earlier settings says nothing about these.
            objectGateway: controller.optionalObjectGateway.flatMap {
                $0.revision == cluster.plan?.objectGateway?.reportedRevision ? $0 : nil
            }.map {
                CephClusterContents.ObjectGateway(
                    isRunning: $0.isRunning, hostnames: $0.hostnames.values, lastError: $0.optionalLastError)
            })

        let devices = try await StorageDevice.query(on: db).filter(\.$agent.$id ~~ records.map(\.$agent.id)).all()
        var osdIDs: [UUID: Int] = [:]
        for osd in controller.osds.values where !osd.isDestroyed {
            guard let agentID = osd.optionalHostname.flatMap({ agentIDs[$0] }) else { continue }
            let local = devices.filter { $0.$agent.id == agentID }
            if let id = device(of: osd, among: local)?.id { osdIDs[id] = Int(osd.id) }
        }
        // Ceph can't always tell an OSD's disk. It is still the one it was.
        let known = Set(osdIDs.values)
        for osd in controller.osds.values where !osd.isDestroyed && !known.contains(Int(osd.id)) {
            if let id = devices.first(where: { $0.osdId == Int(osd.id) })?.id, osdIDs[id] == nil {
                osdIDs[id] = Int(osd.id)
            }
        }
        for device in devices {
            device.osdId = device.id.flatMap { osdIDs[$0] }
            if device.hasChanges { try await device.save(on: db) }
        }
    }

    /// The disk that an OSD uses, among those of its host.
    private static func device(of osd: ObservedCephOsd, among devices: [StorageDevice]) -> StorageDevice? {
        // Ceph's name for a disk is its model and its serial number, or only that.
        if let name = osd.optionalDeviceID {
            let matches = devices.compactMap { device -> (device: StorageDevice, length: Int)? in
                guard let serial = device.serial?.replacing(" ", with: "_"), !serial.isEmpty,
                    name == serial || name.hasSuffix("_" + serial)
                else { return nil }
                return (device, serial.count)
            }
            // One serial number can be the end of another.
            let best = matches.map(\.length).max()
            let closest = matches.filter { $0.length == best }
            if closest.count == 1 { return closest[0].device }
        }
        // The kernel's name is from when the daemon started. Once it has stopped,
        // that may be another disk's.
        guard osd.isUp, let path = osd.optionalDevicePath else { return nil }
        return devices.first { $0.present && $0.devicePath == path }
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
        // A host that failed may not have been able to tell.
        if report.hasOrchestratorKey || report.optionalLastError == nil {
            host.orchestratorKey = report.optionalOrchestratorKey
        }
        host.lastError = report.optionalLastError
        host.observedAt = instant.date
        try await host.save(on: db)
    }

    private static func recordConvergence(
        _ report: ObservedCephCluster, of cluster: CephCluster, at instant: ClusterInstant
    ) {
        // An agent that starts again, or a new controller, first has to look.
        // Never ahead of what was asked, even if the database was restored from an
        // older backup.
        cluster.observedGeneration = min(
            max(report.observedGeneration, cluster.observedGeneration), cluster.generation)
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
        if cluster.observedGeneration == cluster.generation {
            cluster.convergenceDeadline = nil
        } else if cluster.bootstrappedAt != nil, cluster.convergencePhase != nil, cluster.lastError == nil {
            // Moving data can take days. The deadline is for a controller that no
            // longer says anything.
            cluster.convergenceDeadline = instant.date.addingTimeInterval(convergenceBudget)
        }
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
        let disks = try await disks(of: cluster, agentIDs: candidates.map(\.agentID), on: db)
        let replicaCount = cluster.plan?.replicaCount ?? CephClusterPlan.defaultReplicaCount
        let hosts = candidates.map { candidate in
            let record = records[candidate.agentID]
            let planned = cluster.plan?.hosts.first { $0.agentID == candidate.agentID }
            return ManagedCephClusterResponse.Host(
                agentId: candidate.agentID, name: candidate.name, isOnline: candidate.isOnline,
                isStorageController: candidate.agentID == controller?.id, isMember: record?.isEnrolled ?? false,
                runsMonitor: planned?.runsMonitor ?? false, disks: disks[candidate.agentID] ?? [],
                hostname: record?.hostname,
                address: record?.address,
                isAuthorized: cluster.orchestratorKey != nil && record?.orchestratorKey == cluster.orchestratorKey,
                departure: record.flatMap { record in
                    record.departure.map {
                        .init(
                            isLost: $0 == .lost, isDone: !record.isEnrolled,
                            remainingDaemons: cluster.contents?.remainingDaemons?[record.hostname])
                    }
                },
                issue: issue(of: candidate, record: record, cluster: cluster), observedAt: record?.observedAt)
        }.sorted { $0.name < $1.name }
        return CephClusterResponse(
            from: cluster,
            management: ManagedCephClusterResponse(
                conditions: cluster.conditions, containerImage: cluster.containerImage ?? defaultImage,
                replicaCount: replicaCount,
                version: cluster.contents?.version, upgrade: upgrade(of: cluster),
                clusterNetwork: cluster.clusterNetwork, bootstrappedAt: cluster.bootstrappedAt,
                storageController: try controller.map {
                    .init(agentId: try $0.requireID(), name: $0.name, status: $0.statusBasedOnHeartbeat(at: instant))
                },
                storageControllerIssue: StorageControllerAuthority.issue(
                    cluster: cluster, controller: controller, at: instant),
                notices: notices(for: cluster, at: site), hosts: hosts,
                pool: cluster.contents?.pool.map {
                    .init(
                        name: $0.name, replicaCount: replicaCount, storedBytes: $0.storedBytes,
                        availableBytes: $0.availableBytes)
                },
                objectDataLayout: cluster.plan?.objectLayout),
            at: instant.date)
    }

    private static func upgrade(of cluster: CephCluster) -> ManagedCephClusterResponse.Upgrade? {
        guard let wanted = cluster.plan?.upgrade else { return nil }
        let observed = cluster.contents?.upgrade.flatMap { $0.attempt == wanted.attempt ? $0 : nil }
        return ManagedCephClusterResponse.Upgrade(
            containerImage: wanted.image, progress: observed?.progress, message: observed?.message,
            error: observed?.error)
    }

    private static func issue(
        of candidate: StorageControllerAuthority.Candidate, record: CephClusterHostRecord?, cluster: CephCluster
    ) -> String? {
        if let issue = record?.lastError ?? candidate.problem.map({ "The host \($0)" }) ?? record?.orchestratorIssue {
            return issue
        }
        guard let record, let plan = cluster.plan,
            plan.hosts.contains(where: { $0.hostname == record.hostname && $0.agentID != candidate.agentID })
        else { return nil }
        return "Another host of the cluster is also named \(record.hostname), and Ceph tells hosts apart by name"
    }

    private static func disks(
        of cluster: CephCluster, agentIDs: [UUID], on db: any Database
    ) async throws -> [UUID: [ManagedCephClusterResponse.Disk]] {
        let osds = cluster.contents?.osds ?? []
        let leaving = cluster.contents.flatMap { cluster.plan?.leavingOSDs(in: $0) } ?? []
        func state(of osd: CephClusterContents.OSD) -> ManagedCephClusterResponse.Disk.State {
            if osd.isDestroyed == true { return .replaceable }
            if leaving.contains(osd.id) { return .leaving }
            guard osd.isUp else { return .down }
            return osd.isIn ? .up : .out
        }
        let devices = try await StorageDevice.query(on: db).filter(\.$agent.$id ~~ agentIDs).all()
            .filter { ($0.role == .osd && $0.present) || $0.osdId != nil }
        var result = Dictionary(grouping: devices, by: \.$agent.id).mapValues { devices in
            devices.map { device in
                let osd = osds.first { $0.id == device.osdId }
                return ManagedCephClusterResponse.Disk(
                    deviceId: device.id, devicePath: device.devicePath, model: device.model,
                    sizeBytes: device.sizeBytes, osdId: osd?.id, state: osd.map { state(of: $0) } ?? .waiting,
                    usedBytes: osd?.usedBytes, remainingGroups: osd?.remainingGroups,
                    issue: osd == nil && device.stablePath == nil
                        ? "The host has no name for this disk that is made of its serial number, so Ceph can't be "
                            + "told which one it is" : nil)
            }
        }
        // Such as one whose disk is gone.
        let known = Set(devices.compactMap(\.osdId))
        for osd in osds where !known.contains(osd.id) {
            guard let agentID = osd.agentID else { continue }
            result[agentID, default: []].append(
                ManagedCephClusterResponse.Disk(
                    deviceId: nil, devicePath: nil, model: nil, sizeBytes: osd.capacityBytes, osdId: osd.id,
                    state: state(of: osd), usedBytes: osd.usedBytes, remainingGroups: osd.remainingGroups,
                    issue: nil))
        }
        return result.mapValues { disks in
            disks.sorted { ($0.devicePath ?? "", $0.osdId ?? 0) < ($1.devicePath ?? "", $1.osdId ?? 0) }
        }
    }

    private static func notices(for cluster: CephCluster, at site: Site) -> [String] {
        guard cluster.bootstrappedAt != nil else { return [] }
        var notices: [String] = []
        if cluster.statusDetails?.monCount == 1 {
            notices.append(
                "The cluster has one monitor, so it stops when that host does. It gets three once three hosts "
                    + "belong to it")
        }
        let isSingleCopy = cluster.plan?.replicaCount == 1
        if cluster.plan?.hasPool != true {
            notices.append(
                "Projects can use the cluster once \(isSingleCopy ? "a host has" : "three hosts have") a disk in it")
        }
        if isSingleCopy {
            notices.append(
                "The cluster keeps one copy of everything, so a disk that breaks takes the volumes of all projects "
                    + "with it. It can keep three once three hosts have a disk in it")
        } else if isMakingCopies(cluster) {
            notices.append(
                "Ceph is making three copies of everything. Until that is done, a disk that breaks can still take "
                    + "the volumes of all projects with it")
        }
        if site.status != .active {
            notices.append("The site isn't active, so Ceph gets no new hosts and disks")
        }
        return notices
    }
}
