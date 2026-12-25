import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Which agent may be the storage controller of a site's managed Ceph cluster,
/// and whether the one that is can do its job (STR-157).
///
/// The same shape as `SiteNetworkAuthority`, with two differences. A site gets a
/// Ceph cluster only when somebody asks for one, so that is when a controller is
/// picked, and not when an agent joins. And once the cluster exists the job needs
/// its admin keyring, so not every eligible host can take over.
enum StorageControllerAuthority {
    /// A member of the site, as far as the choice needs it.
    struct Candidate: Sendable {
        let agentID: UUID
        let name: String
        let isOnline: Bool
        /// Why the host can't run the cluster's daemons. Nil when it can.
        let problem: String?
    }

    /// Every agent of the site, best choice first: hosts that can do it, then
    /// those that aren't the network controller, so that one crashed host
    /// doesn't take both jobs down. Names decide the rest.
    static func candidates(at site: Site, instant: ClusterInstant, on db: any Database) async throws -> [Candidate] {
        let siteID = try site.requireID()
        let agents = try await Agent.query(on: db).filter(\.$site.$id == siteID).all()
        let supported = try await supportingAgents(siteID: siteID, on: db)
        let networkControllerID = site.$networkControllerAgent.id
        return try agents.map { agent in
            let id = try agent.requireID()
            return Candidate(
                agentID: id, name: agent.name, isOnline: agent.isOnline(at: instant),
                problem: problem(with: agent, isSupported: supported.contains(id), at: instant))
        }.sorted {
            let left = ($0.problem == nil ? 0 : 1, $0.agentID == networkControllerID ? 1 : 0, $0.name)
            let right = ($1.problem == nil ? 0 : 1, $1.agentID == networkControllerID ? 1 : 0, $1.name)
            return left < right
        }
    }

    /// The agents of the site that agreed to take part in managed clusters.
    static func supportingAgents(siteID: UUID, on db: any Database) async throws -> Set<UUID> {
        try await agents(siteID: siteID, supporting: AgentProtocolCompatibility.cephCluster, on: db)
    }

    /// The agents of the site that agreed to `capability`.
    static func agents(siteID: UUID, supporting capability: String, on db: any Database) async throws -> Set<UUID> {
        guard let sql = db as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        struct Row: Decodable { let id: UUID }
        return Set(
            try await sql.raw(
                """
                SELECT id FROM agents WHERE site_id = \(bind: siteID)
                    AND protocol_capabilities::jsonb @> to_jsonb(\(bind: capability)::text)
                """
            ).all(decoding: Row.self).map(\.id))
    }

    /// Why `agent` can't run a cluster's daemons right now, completing the
    /// sentence "node-2 …". Nil when it can.
    static func problem(with agent: Agent, isSupported: Bool, at instant: ClusterInstant) -> String? {
        guard isSupported else { return "runs an agent that is too old for this" }
        guard agent.isOnline(at: instant) else { return "is offline" }
        guard let observation = agent.dependencyObservations.first(where: { $0.id == .cephCluster }) else {
            return "hasn't reported yet whether it can run Ceph"
        }
        // A host whose site has no cluster yet reports what it lacks without
        // being unhealthy.
        guard let reason = observation.optionalReason else { return nil }
        return "isn't ready to run Ceph: \(reason.message)"
    }

    /// The controller for a new cluster: `requested`, or the best candidate.
    static func choose(
        _ requested: UUID?, from candidates: [Candidate], site: Site
    ) throws -> Candidate {
        if let requested {
            guard let candidate = candidates.first(where: { $0.agentID == requested }) else {
                throw Abort(.badRequest, reason: "storageControllerAgentId must name an agent of site '\(site.name)'")
            }
            if let problem = candidate.problem {
                throw Abort(
                    .conflict, reason: "Agent '\(candidate.name)' can't be the storage controller: it \(problem)")
            }
            return candidate
        }
        guard let best = candidates.first else {
            throw Abort(.conflict, reason: "Site '\(site.name)' has no agents, so nothing can run a Ceph cluster there")
        }
        guard best.problem == nil else {
            let hosts = candidates.map { "\($0.name) \($0.problem ?? "")" }.joined(separator: ". ")
            throw Abort(.conflict, reason: "No agent of site '\(site.name)' can be its storage controller. \(hosts)")
        }
        return best
    }

    /// Why the cluster's storage controller can't do its job, for the API. Nil
    /// while it can.
    ///
    /// The cluster itself goes on without it. Only changes wait.
    static func issue(cluster: CephCluster, controller: Agent?, at instant: ClusterInstant) -> String? {
        guard let controller else { return "The cluster has no storage controller, so nothing can change it" }
        if let fault = SiteNetworkAuthority.offlineFault(controller, at: instant) {
            return "Storage controller '\(controller.name)' \(fault.phrase), so changes to the cluster wait"
        }
        return nil
    }
}
