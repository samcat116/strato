import Fluent
import Foundation
import StratoShared
import Vapor

/// Has one agent of a site look at the Ceph cluster that an operator connected to
/// it, so that its health and usage are known (STR-158).
enum ExternalCephObserver {
    /// The cluster that `agent` should look at. Nil when there is none, or when
    /// another agent does it.
    static func desired(
        for agent: Agent, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> DesiredCephObserver? {
        let siteID = agent.$site.id
        guard
            let cluster = try await CephCluster.query(on: db)
                .filter(\.$site.$id == siteID).filter(\.$managed == false).first(),
            let secretID = cluster.$keyringSecret.id, let fsid = UUID(uuidString: cluster.fsid),
            try await observer(siteID: siteID, on: db) == agent.requireID(),
            let secret = try await StoredSecret.find(secretID, on: db)
        else { return nil }
        return DesiredCephObserver(
            clusterId: try cluster.requireID(), fsid: fsid, monEndpoints: cluster.monEndpoints,
            clientName: cluster.clientName, keyring: try secrets.decrypt(secret.encryptedValue))
    }

    /// The agent that looks: the first by name of those that can. When it goes
    /// offline, the next one gets the job with its next sync.
    static func observer(siteID: UUID, on db: any Database) async throws -> UUID? {
        let able = try await StorageControllerAuthority.agents(
            siteID: siteID, supporting: AgentProtocolCompatibility.cephObserver, on: db)
        let instant = try await ClusterClock.read(on: db)
        return try await Agent.query(on: db).filter(\.$id ~~ Array(able)).sort(\.$name).all()
            .first { agent in
                agent.isOnline(at: instant)
                    && agent.dependencyObservations.contains {
                        $0.id == .cephClient && $0.functionalState == .healthy
                    }
            }?.requireID()
    }

    static func record(
        _ report: ObservedCephObserver, from agent: Agent, at instant: ClusterInstant, on db: any Database
    ) async throws {
        try await db.transaction { db in
            guard let clusterID = UUID(uuidString: report.clusterID),
                let cluster = try await ManagedCephCluster.locked(clusterID, on: db),
                !cluster.managed, cluster.$site.id == agent.$site.id
            else { return }
            if let status = report.optionalStatus {
                cluster.record(status, at: instant.date)
            } else {
                // How full it was then is still useful for a while.
                cluster.health = .unknown
                cluster.observationError = report.optionalLastError
            }
            try await cluster.save(on: db)
        }
    }
}
