import Fluent
import Testing
import Vapor

@testable import App

/// Which hosts a change woke, and which it should have.
package struct WokenHosts {
    /// The names of the hosts whose desired state the change altered.
    package let affected: Set<String>
    package let woken: Set<String>

    /// Hosts that only learn of the change with their next poll.
    package var missed: Set<String> { affected.subtracting(woken) }

    /// Compares every host's desired state before and after `change`.
    package static func during(
        on app: Application, _ change: () async throws -> Void
    ) async throws -> WokenHosts {
        let polls = app.desiredStatePollRegistry
        // Rings of an earlier change may still be held back.
        try await settle(polls)
        let before = try await digests(app)
        let deliveries = await polls.deliveryCount
        try await change()
        try await settle(polls)

        var affected: Set<String> = []
        for (name, digest) in try await digests(app) where before[name] != digest { affected.insert(name) }
        var woken: Set<String> = []
        for agent in try await Agent.query(on: app.db).all()
        where await polls.hasDelivery(for: agent.identity.key, after: deliveries) {
            woken.insert(agent.name)
        }
        return WokenHosts(affected: affected, woken: woken)
    }

    /// Rings are delivered together, so once one of our own is, so are all
    /// earlier ones.
    private static func settle(_ polls: DesiredStatePollRegistry) async throws {
        let marker = "woken-hosts-\(UUID())"
        let count = await polls.deliveryCount
        await polls.ring(agentKey: marker)
        await polls.wait(agentKey: marker, until: .now + .seconds(10), after: count)
        try #require(await polls.hasDelivery(for: marker, after: count), "doorbells are not delivered")
    }

    private static func digests(_ app: Application) async throws -> [String: String] {
        var digests: [String: String] = [:]
        for agent in try await Agent.query(on: app.db).all() {
            let state = try await app.desiredStateAssembler.assemble(agentId: agent.requireID().uuidString)
            digests[agent.name] = try DesiredStateDigest.digest(of: state)
        }
        return digests
    }
}
