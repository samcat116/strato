import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Networks without IPv4 need an agent that knows them. An older one gives them
/// no router, so their guests would have no route, DNS or metadata.
///
/// An agent that has never registered counts as able.
enum IPv6OnlyNetworkSupport {
    struct Host: Decodable, Sendable {
        let id: UUID
        let name: String
    }

    /// The site's hosts whose agents are too old, by name.
    static func outdatedHosts(at siteID: UUID, on db: any Database) async throws -> [Host] {
        try await db.requireSQL().raw(
            """
            SELECT id, name FROM agents
            WHERE site_id = \(bind: siteID) AND NOT protocol_capabilities::jsonb
                @> to_jsonb(\(bind: AgentProtocolCompatibility.ipv6OnlyNetworks)::text)
            ORDER BY name
            """
        ).all(decoding: Host.self)
    }

    /// Whether this agent is too old for a network that the site already has.
    static func isOutdated(agentID: UUID, for siteID: UUID, on db: any Database) async throws -> Bool {
        guard try await siteHasIPv6OnlyNetwork(siteID, on: db) else { return false }
        return try await db.requireSQL().raw(
            """
            SELECT id FROM agents
            WHERE id = \(bind: agentID) AND NOT protocol_capabilities::jsonb
                @> to_jsonb(\(bind: AgentProtocolCompatibility.ipv6OnlyNetworks)::text)
            """
        ).first() != nil
    }

    static func siteHasIPv6OnlyNetwork(_ siteID: UUID, on db: any Database) async throws -> Bool {
        try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id == siteID).filter(\.$subnet == nil).count() > 0
    }

    /// The hosts that can't take a workload on these networks. Throws when the
    /// site's network controller is one of them, because no host would do then.
    static func unusableHosts(forNetworkIDs ids: [UUID], on db: any Database) async throws -> [Host] {
        guard !ids.isEmpty,
            let network = try await LogicalNetwork.query(on: db)
                .filter(\.$id ~~ Set(ids)).filter(\.$subnet == nil).with(\.$site).first()
        else { return [] }
        let outdated = try await outdatedHosts(at: network.$site.id, on: db)
        if let controller = outdated.first(where: { $0.id == network.site.$networkControllerAgent.id }) {
            throw Abort(.conflict, reason: reason([controller.name], consequence: "Update the agent"))
        }
        return outdated
    }

    static func reason(_ names: [String], consequence: String) -> String {
        "\(names.joined(separator: ", ")) runs an agent that is too old for networks without IPv4. \(consequence)"
    }
}
