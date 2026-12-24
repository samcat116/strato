import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// An agent is identified by its trust domain and name together (issue #613).
@Suite("Agent identity scope", .serialized, .postgresFixture)
final class AgentIdentityScopeTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    // MARK: - Agent-name collisions across trust domains

    @Test("Two trust domains can each enroll the same agent name")
    func enrollmentNamesAreScopedPerTrustDomain() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let orgA = try await builder.createOrganization(name: "TD Org A")
            let orgB = try await builder.createOrganization(name: "TD Org B")

            let domainA = "one.example"
            let domainB = "two.example"

            let enrollmentA = AgentEnrollment(
                agentName: "agent-1",
                spiffeID: "spiffe://\(domainA)/agent/agent-1",
                trustDomain: domainA,
                organizationScope: .organization(try orgA.requireID())
            )
            try await enrollmentA.save(on: app.db)

            // The name alone is not unique.
            let enrollmentB = AgentEnrollment(
                agentName: "agent-1",
                spiffeID: "spiffe://\(domainB)/agent/agent-1",
                trustDomain: domainB,
                organizationScope: .organization(try orgB.requireID())
            )
            try await enrollmentB.save(on: app.db)

            let count = try await AgentEnrollment.query(on: app.db)
                .filter(\.$agentName == "agent-1")
                .count()
            #expect(count == 2)
        }
    }

    @Test("Same-named agents in different trust domains are distinct rows and distinct sockets")
    func agentNamesAreScopedPerTrustDomain() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let orgA = try await builder.createOrganization(name: "Agent TD Org A")
            let orgB = try await builder.createOrganization(name: "Agent TD Org B")

            let domainA = "one.example"
            let domainB = "two.example"

            let idAString = try await builder.registerAgent(
                on: app, named: "agent-1", trustDomain: domainA,
                organizationScope: .organization(try orgA.requireID()))
            let idBString = try await builder.registerAgent(
                on: app, named: "agent-1", trustDomain: domainB,
                organizationScope: .organization(try orgB.requireID()))
            let idA = try #require(UUID(uuidString: idAString))
            let idB = try #require(UUID(uuidString: idBString))

            // Two rows, not one row re-registered: a name-keyed lookup would
            // have found the first agent and handed it the second registration.
            #expect(idA != idB)

            let rowA = try #require(try await Agent.find(idA, on: app.db))
            let rowB = try #require(try await Agent.find(idB, on: app.db))
            #expect(rowA.$organization.id == orgA.id)
            #expect(rowB.$organization.id == orgB.id)
            #expect(rowA.identity.key == "spiffe://\(domainA)/agent/agent-1")
            #expect(rowB.identity.key != rowA.identity.key)
        }
    }

    // MARK: - Operator teardown actually tears down

    @Test("forceUnregisterAgent removes the agent's socket registration")
    func forceUnregisterRemovesSocketRegistration() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Teardown Org")
            let site = Site(
                name: "Teardown Site", organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)

            let agentID = try await app.agentService.registerAgent(
                Self.registration(name: "teardown-agent"),
                identity: AgentIdentity(
                    trustDomain: PlatformTrustDomain.current, name: "teardown-agent"),
                siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))

            let row = try #require(try await Agent.find(agentID, on: app.db))

            // Registration publishes the agent's presence under its identity
            // key; the operator teardown path must clear the same key, or the
            // stale-agent sweep keeps skipping a node the operator just tore
            // down. Passing the bare name here silently did nothing, because
            // nothing is keyed by name any more — which is exactly the
            // regression this guards. `forceUnregisterAgent` now takes an
            // `AgentIdentity`, so repeating the mistake is a compile error.
            #expect(await app.coordination.isAgentPresent(agentKey: row.identity.key) == true)
            await app.replicaBridge.recordRoute(agentKey: row.identity.key)

            #expect(await app.agentService.forceUnregisterAgent(row.identity) == .confirmed)

            #expect(await app.coordination.isAgentPresent(agentKey: row.identity.key) == false)
        }
    }

    private static func registration(name: String) -> AgentRegisterMessage {
        AgentRegisterMessage(
            agentId: name,
            hostname: "test-host",
            version: "1.0.0",
            resources: AgentResources(
                totalCPU: 16, availableCPU: 16,
                totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: 1 << 40
            ),
            protocolOffer: .with { $0.major = UInt32(Int(AgentProtocolCompatibility.major)) }
        )
    }
}
