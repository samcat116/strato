import Fluent
import Foundation
import StratoShared
import Vapor

struct UpgradeCephClusterRequest: Content, ValidatedRequestBody {
    /// The image to move Ceph's daemons to. The one of an upgrade that stopped at
    /// an error makes Ceph go on with it.
    var containerImage: String

    mutating func validate() throws { containerImage = try ManagedCephCluster.validatedImage(containerImage) }
}

struct UpdateCephReplicaCountRequest: Content, ValidatedRequestBody {
    var replicaCount: Int

    mutating func validate() throws { try ManagedCephCluster.validateReplicaCount(replicaCount) }
}

/// What an operator can do with a managed cluster that is in use: take disks and
/// hosts out of it, have it keep more copies, and change Ceph's version (STR-159).
///
/// Each only changes what the cluster is to be. The storage controller carries it
/// out, which takes hours when there is much data to move, and all of it can be
/// called off until then. In every function `cluster` must be locked, and is
/// saved at the end.
extension ManagedCephCluster {
    // MARK: Disks

    /// Has an OSD leave the cluster. One that still runs is emptied first, and one
    /// that is down is written off.
    /// - Parameter isReplaced: Whether the host gets a new disk for it, which then
    ///   takes over the OSD's number.
    static func removeOSD(
        _ id: Int, isReplaced: Bool, from cluster: CephCluster, on db: any Database
    ) async throws {
        let instant = try await ClusterClock.read(on: db)
        var plan = try requireQuiet(cluster)
        let contents = cluster.contents
        guard let contents, let osd = contents.osds.first(where: { $0.id == id }) else {
            throw Abort(.notFound, reason: "The cluster has no OSD \(id)")
        }
        guard !plan.departures.contains(where: { $0.agentID == osd.agentID }) else {
            throw Abort(.conflict, reason: "OSD \(id) already goes with its host, which is leaving the cluster")
        }
        if osd.isDestroyed == true, isReplaced { return }
        if osd.isUp {
            try requireAllCopies(cluster)
            guard contents.hasRoom(without: plan.leavingOSDs(in: contents).union([id]), for: plan) else {
                guard plan.hostCount > 1 else {
                    throw Abort(
                        .conflict,
                        reason: "The other disks have no room for what is on OSD \(id), and the cluster keeps no other "
                            + "copy of it. Strato keeps the disks below \(Self.ceilingPercent)% full. Add disks first")
                }
                throw Abort(
                    .conflict,
                    reason: "The other disks have no room for a copy of everything on OSD \(id). Every copy goes to "
                        + "another host, and Strato keeps the disks below \(Self.ceilingPercent)% full. Add disks "
                        + "first. If you have to swap this very disk, pull it out, and replace it here once Ceph "
                        + "shows it as down")
            }
        } else if osd.isDestroyed != true {
            guard let agentID = osd.agentID, let agent = try await Agent.find(agentID, on: db),
                agent.isOnline(at: instant)
            else {
                throw Abort(
                    .conflict,
                    reason: "The host of OSD \(id) is offline, so its disk may be fine. Bring the host back, or take "
                        + "the host out of the cluster if it is lost")
            }
            try requireOtherCopies(plan, of: "OSD \(id)")
        }

        let device = try await device(ofOSD: id, in: cluster, on: db)
        if let device {
            // Otherwise Ceph takes the disk again once it is erased.
            device.role = .unassigned
            if !osd.isUp, isReplaced {
                device.failedAt = instant.date
                device.state = .faulted
            }
            try await device.save(on: db)
        }
        plan.removals.removeAll { $0.osdID == id }
        plan.removals.append(CephClusterPlan.Removal(osdID: id, keepsID: isReplaced))
        plan.removals.sort { $0.osdID < $1.osdID }
        try await change(cluster, to: plan, at: instant, on: db)
    }

    /// Calls the removal of an OSD off.
    static func keepOSD(_ id: Int, in cluster: CephCluster, on db: any Database) async throws {
        var plan = cluster.plan ?? CephClusterPlan()
        guard plan.removals.contains(where: { $0.osdID == id }) else { return }
        plan.removals.removeAll { $0.osdID == id }
        if let device = try await device(ofOSD: id, in: cluster, on: db) {
            device.role = .osd
            device.failedAt = nil
            try await device.save(on: db)
        }
        try await change(cluster, to: plan, at: try await ClusterClock.read(on: db), on: db)
    }

    private static func device(
        ofOSD id: Int, in cluster: CephCluster, on db: any Database
    ) async throws -> StorageDevice? {
        let agentIDs = try await Agent.query(on: db).filter(\.$site.$id == cluster.$site.id).all(\.$id)
        return try await StorageDevice.query(on: db)
            .filter(\.$agent.$id ~~ agentIDs).filter(\.$osdId == id).first()
    }

    // MARK: Hosts

    /// Has a host leave the cluster.
    /// - Parameter isLost: The host is broken for good. Its copies are written off
    ///   instead of moved.
    static func removeHost(
        _ agentID: UUID, isLost: Bool, from cluster: CephCluster, on db: any Database
    ) async throws {
        let instant = try await ClusterClock.read(on: db)
        let plan = try requireQuiet(cluster)
        let record = try await requireMember(agentID, of: cluster, on: db)
        let agent = try await record.$agent.get(on: db)
        guard cluster.$storageControllerAgent.id != agentID else {
            throw Abort(
                .conflict,
                reason: "'\(agent.name)' is the cluster's storage controller. Make another host the storage "
                    + "controller first")
        }
        guard agent.isOnline(at: instant) != isLost else {
            throw Abort(
                .conflict,
                reason: isLost
                    ? "'\(agent.name)' is online, so its data can be moved. Only a host that is offline can be lost"
                    : "'\(agent.name)' is offline, so nothing can be moved off it. Bring it back, or say that it is "
                        + "lost")
        }
        if isLost, cluster.contents?.osds.contains(where: { $0.agentID == agentID }) == true {
            try requireOtherCopies(plan, of: "'\(agent.name)'")
        }
        if !isLost { try requireAllCopies(cluster) }
        if !isLost, let contents = cluster.contents {
            let own = Set(contents.osds.filter { $0.agentID == agentID }.map(\.id))
            guard
                own.isEmpty
                    || contents.hasRoom(
                        without: plan.leavingOSDs(in: contents).union(own), for: plan)
            else {
                throw Abort(
                    .conflict,
                    reason: "The other hosts have no room for a copy of everything on '\(agent.name)'. Every copy goes "
                        + "to another host, so at least \(plan.hostCount) "
                        + "\(plan.hostCount == 1 ? "other needs a disk" : "others need disks"), and Strato "
                        + "keeps them below \(Self.ceilingPercent)% full")
            }
        }
        record.departure = isLost ? .lost : .moving
        try await record.save(on: db)
        try await change(cluster, to: plan, at: instant, on: db)
    }

    /// Has a host stay in the cluster, or join it again.
    static func keepHost(_ agentID: UUID, in cluster: CephCluster, on db: any Database) async throws {
        guard let record = try await record(of: agentID, in: cluster, on: db) else {
            throw Abort(.notFound, reason: "The cluster has no such host")
        }
        guard record.departure != nil else { return }
        record.departure = nil
        try await record.save(on: db)
        try await change(
            cluster, to: cluster.plan ?? CephClusterPlan(), at: try await ClusterClock.read(on: db), on: db)
    }

    private static func record(
        of agentID: UUID, in cluster: CephCluster, on db: any Database
    ) async throws -> CephClusterHostRecord? {
        try await CephClusterHostRecord.query(on: db)
            .filter(\.$cluster.$id == cluster.requireID()).filter(\.$agent.$id == agentID).first()
    }

    private static func requireMember(
        _ agentID: UUID, of cluster: CephCluster, on db: any Database
    ) async throws -> CephClusterHostRecord {
        guard let record = try await record(of: agentID, in: cluster, on: db), hasPart(record, in: cluster)
        else { throw Abort(.notFound, reason: "The host doesn't belong to the cluster") }
        return record
    }

    /// Whether Ceph uses the host, is about to, or could still log in there.
    private static func hasPart(_ record: CephClusterHostRecord, in cluster: CephCluster) -> Bool {
        record.isEnrolled || cluster.plan?.hosts.contains { $0.agentID == record.$agent.id } == true
            || (record.orchestratorKey != nil && record.departure != .lost)
    }

    /// Refuses to let go of an agent whose host still belongs to a cluster: Ceph
    /// would keep looking for it, and its copies would be missing. The cluster's
    /// orchestrator could also still log in there as root.
    /// - Parameter mayBeLost: Whether the agent goes for good, so that it is fine if
    ///   its host was given up and never confirmed that it dropped the key.
    static func requireNoPart(
        of agent: Agent, before action: String, mayBeLost: Bool = false, on db: any Database
    ) async throws {
        try await requireNotController(agent, before: action, on: db)
        let agentID = try agent.requireID()
        for record in try await CephClusterHostRecord.query(on: db).filter(\.$agent.$id == agentID)
            .with(\.$cluster).all()
        {
            guard !hasPart(record, in: record.cluster) else {
                throw Abort(
                    .conflict,
                    reason: "The host of agent '\(agent.name)' belongs to its site's Ceph cluster. Take it out of the "
                        + "cluster before \(action)")
            }
            guard record.orchestratorKey == nil || mayBeLost else {
                throw Abort(
                    .conflict,
                    reason: "The site's Ceph cluster may still be able to log in to the host of agent '\(agent.name)'. "
                        + "Start the agent, which then removes the cluster's SSH key, before \(action)")
            }
        }
    }

    // MARK: Copies

    /// Refuses to write off the only copy of something. Ceph would wait for it for
    /// good, and so would every VM that needs it.
    private static func requireOtherCopies(_ plan: CephClusterPlan, of lost: String) throws {
        guard plan.replicaCount == 1, plan.hasPool else { return }
        throw Abort(
            .conflict,
            reason: "The cluster keeps one copy of everything, so nothing can replace what is on \(lost). Bring it "
                + "back. If that can't be done, the volumes in this cluster are lost")
    }

    /// Has the cluster keep more copies of everything, once there are hosts for them.
    static func setReplicaCount(_ count: Int, of cluster: CephCluster, on db: any Database) async throws {
        guard cluster.managed, var plan = cluster.plan else {
            throw Abort(.conflict, reason: "The cluster has no hosts yet")
        }
        guard count != plan.replicaCount else { return }
        guard count > plan.replicaCount else {
            throw Abort(.conflict, reason: "A cluster can't go back to fewer copies")
        }
        if plan.hasPool {
            plan = try requireQuiet(cluster)
            guard plan.departures.isEmpty, plan.removals.isEmpty else {
                throw Abort(.conflict, reason: "Wait until the disks and hosts that are leaving the cluster are out")
            }
            guard let contents = cluster.contents, contents.hasRoom(without: [], for: plan, copies: count) else {
                throw Abort(
                    .conflict,
                    reason: "\(count) copies need disks on \(count) hosts, because each goes to another host, and room "
                        + "for all data on each of them. Strato keeps the disks below \(Self.ceilingPercent)% full")
            }
            plan.copiesRaisedAt = cluster.generation + 1
        }
        plan.replicaCount = count
        try await change(cluster, to: plan, at: try await ClusterClock.read(on: db), on: db)
    }

    // MARK: Version

    static func upgrade(_ cluster: CephCluster, to image: String, on db: any Database) async throws {
        guard cluster.managed, cluster.bootstrappedAt != nil, var plan = cluster.plan else {
            throw Abort(.conflict, reason: "There is no cluster yet that could be upgraded")
        }
        try requireAllCopies(cluster)
        guard image != cluster.containerImage || plan.upgrade != nil else {
            throw Abort(.conflict, reason: "The cluster already runs \(image)")
        }
        guard plan.departures.isEmpty, plan.removals.isEmpty else {
            throw Abort(.conflict, reason: "Wait until the disks and hosts that are leaving the cluster are out")
        }
        guard plan.hosts.count > 1 else {
            throw Abort(
                .conflict,
                reason: "Ceph can only be upgraded with a second host, which stands in while the first one's manager "
                    + "restarts")
        }
        plan.upgrade = CephClusterPlan.Upgrade(image: image, attempt: cluster.generation + 1)
        try await change(cluster, to: plan, at: try await ClusterClock.read(on: db), on: db)
    }

    /// Stops an upgrade where it is. The daemons that already changed keep their
    /// new version.
    static func stopUpgrade(of cluster: CephCluster, on db: any Database) async throws {
        guard var plan = cluster.plan, plan.upgrade != nil else { return }
        plan.upgrade = nil
        try await change(cluster, to: plan, at: try await ClusterClock.read(on: db), on: db)
    }

    // MARK: Helpers

    static var ceilingPercent: Int { Int((CephCapacityAdmission.admissionCeilingRatio * 100).rounded()) }

    /// The plan of a cluster that disks and hosts can leave now.
    private static func requireQuiet(_ cluster: CephCluster) throws -> CephClusterPlan {
        guard cluster.managed, cluster.bootstrappedAt != nil, let plan = cluster.plan else {
            throw Abort(.conflict, reason: "The cluster has no hosts yet")
        }
        guard plan.upgrade == nil else {
            throw Abort(.conflict, reason: "Ceph is being upgraded. Wait until that is done, or stop it")
        }
        return plan
    }

    /// Until Ceph has made the copies that were asked for, a disk can still hold the
    /// only one, and what is used doesn't say how much there is to store. What is
    /// lost for good may go nevertheless: its monitor has to move for the copies to be
    /// finished, and the storage controller waits until all data is available.
    private static func requireAllCopies(_ cluster: CephCluster) throws {
        guard isMakingCopies(cluster) else { return }
        throw Abort(.conflict, reason: "Wait until Ceph has made three copies of everything")
    }

    static func isMakingCopies(_ cluster: CephCluster) -> Bool {
        (cluster.plan?.copiesRaisedAt).map { cluster.observedGeneration < $0 } ?? false
    }

    private static func change(
        _ cluster: CephCluster, to plan: CephClusterPlan, at instant: ClusterInstant, on db: any Database
    ) async throws {
        let isChanged = cluster.plan != plan
        cluster.plan = plan
        if try await !replan(cluster, at: instant, on: db), isChanged { advance(cluster, at: instant) }
        try await cluster.save(on: db)
    }
}

extension CephClusterContents {
    /// Whether everything still fits, with every copy on another host, when some
    /// OSDs are gone.
    /// - Parameter copies: How many there are to be. As many as now when nil.
    func hasRoom(without leaving: Set<Int>, for plan: CephClusterPlan, copies: Int? = nil) -> Bool {
        let copies = copies ?? plan.replicaCount
        let staying = osds.filter { $0.isUp && $0.isIn && !leaving.contains($0.id) }
        let hosts = Dictionary(grouping: staying) { $0.hostname ?? "" }.values.map { osds in
            Double(osds.reduce(0) { $0 + $1.capacityBytes }) * CephCapacityAdmission.admissionCeilingRatio
        }
        guard !plan.hasPool || hosts.count >= max(copies, plan.hostCount) else { return false }
        let used = Double(osds.reduce(0) { $0 + $1.usedBytes })
        // A host can't hold more than one copy of anything, however large it is.
        func fits(_ total: Double, over parts: Int) -> Bool {
            let part = total / Double(parts)
            return hosts.reduce(0) { $0 + min($1, part) } >= total * 0.999
        }
        guard fits(used / Double(plan.replicaCount) * Double(copies), over: copies) else { return false }
        // The same goes for the parts of split objects. How much of the data those
        // are isn't known. If there is room for all of it in either way, there also
        // is for any mix.
        return plan.objectLayout?.hostCount.map { fits(used, over: $0) } ?? true
    }
}
