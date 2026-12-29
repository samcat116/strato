import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Which agent talks to a site's S3 gateway.
///
/// One at a time, because the gateway has no way to tell an agent with old
/// orders from one with new ones. The choice is therefore kept, and another
/// agent takes over only after the last one was silent for
/// `SiteNetworkAuthority.controllerOfflineGrace`. An agent stops by itself
/// before that, once it had no sync for four minutes (`ObjectStorageManager`).
enum ObjectStorageAuthority {
    /// Keeps the gateway's agent if it can go on, or picks the best other one.
    /// Returns whether that changed anything. The caller holds the gateway's row
    /// and saves it.
    static func choose(for gateway: ObjectStorageGateway, at instant: ClusterInstant, on db: any Database) async throws
        -> Bool
    {
        let siteID = gateway.$site.id
        let supported = try await StorageControllerAuthority.agents(
            siteID: siteID, supporting: AgentProtocolCompatibility.objectStorage, on: db)
        let agents = try await Agent.query(on: db).filter(\.$id ~~ Array(supported)).all()
        let current = gateway.$managingAgent.id
        if let current, let last = try await Agent.find(current, on: db), !isGone(last, at: instant),
            // One that can't do all of it any more has to go, but only once it can be
            // told to stop.
            supported.contains(current) || !last.isOnline(at: instant)
        {
            return false
        }
        // One agent on the network controller's host would be one more thing that
        // its crash takes down.
        let controllerID = try await Site.find(siteID, on: db)?.$networkControllerAgent.id
        let next = agents.filter { $0.isOnline(at: instant) }.min {
            ($0.id == controllerID ? 1 : 0, $0.name) < ($1.id == controllerID ? 1 : 0, $1.name)
        }
        // Without a better one, the old one may still come back.
        guard let next, next.id != current else { return false }
        gateway.$managingAgent.id = next.id
        // What the last one saw isn't what this one will.
        gateway.observedAt = nil
        gateway.lastError = nil
        return true
    }

    private static func isGone(_ agent: Agent, at instant: ClusterInstant) -> Bool {
        guard !agent.administrativelyOffline, let heartbeat = agent.lastHeartbeat else { return true }
        return instant.date.timeIntervalSince(heartbeat) > SiteNetworkAuthority.controllerOfflineGrace
    }

    /// Why changes don't get to the gateway right now. Nil while they do.
    static func issue(of gateway: ObjectStorageGateway, at instant: ClusterInstant, on db: any Database) async throws
        -> String?
    {
        guard let id = gateway.$managingAgent.id, let agent = try await Agent.find(id, on: db) else {
            return "No agent of this site is online and recent enough to manage object storage"
        }
        guard agent.isOnline(at: instant) else {
            return "Agent '\(agent.name)', which manages the gateway, is offline. Another one takes over after five "
                + "minutes if the site has one"
        }
        guard
            try await StorageControllerAuthority.agents(
                siteID: gateway.$site.id, supporting: AgentProtocolCompatibility.objectStorage, on: db
            ).contains(id)
        else {
            return "Agent '\(agent.name)' is too old to manage the gateway. Update it, or another agent of the site"
        }
        return nil
    }

    /// Runs on every maintenance tick, on every replica.
    static func sweep(app: Application, at instant: ClusterInstant) async {
        do {
            let changed = try await ObjectStorageKeys.sweep(app: app, at: instant)
            for id in try await ObjectStorageGateway.query(on: app.db).all(\.$id) {
                let agents: [UUID?] = try await app.db.transaction { db in
                    guard let gateway = try await locked(id, on: db) else { return [] }
                    let last = gateway.$managingAgent.id
                    guard try await choose(for: gateway, at: instant, on: db) else {
                        return changed.contains(id) ? [last] : []
                    }
                    try await gateway.save(on: db)
                    return [last, gateway.$managingAgent.id]
                }
                for agent in agents.compactMap({ $0 }) {
                    await app.agentService.syncDesiredState(agentId: agent.uuidString)
                }
            }
        } catch {
            app.logger.error("Could not look after object storage: \(error)")
        }
    }

    static func locked(_ id: UUID, on db: any Database) async throws -> ObjectStorageGateway? {
        guard let sql = db as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("SELECT id FROM object_storage_gateways WHERE id = \(bind: id) FOR UPDATE").run()
        return try await ObjectStorageGateway.find(id, on: db)
    }
}
