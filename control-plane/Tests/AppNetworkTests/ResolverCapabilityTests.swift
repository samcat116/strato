import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// `ResolverCapability` answers in SQL what `Agent.effectiveResolverCapable`
/// answered in Swift when the agent's last report arrived. These tests hold the
/// two to the same verdict.
@Suite("Resolver Capability Tests", .serialized, .postgresFixture)
final class ResolverCapabilityTests {

    /// One agent whose report differs from a usable one in a single way.
    struct Report: Sendable {
        let name: String
        var resolverCapable = true
        var receivedSecondsAgo: TimeInterval? = 5
        var observations: [NodeDependencyObservation] = [ResolverCapabilityTests.observation()]
        let capable: Bool
    }

    static let reports: [Report] = [
        Report(name: "healthy", capable: true),
        Report(name: "degraded", observations: [observation(state: .degraded)], capable: true),
        Report(
            name: "unrelated-failure",
            observations: [observation(), observation(.libvirt, state: .unhealthy, affects: [.qemuPlacement])],
            capable: true),
        Report(name: "not-advertised", resolverCapable: false, capable: false),
        Report(name: "never-reported", receivedSecondsAgo: nil, observations: [], capable: false),
        Report(name: "no-receipt-time", receivedSecondsAgo: nil, capable: false),
        Report(name: "silent-for-a-week", receivedSecondsAgo: 7 * 86_400, capable: true),
        Report(name: "from-the-future", receivedSecondsAgo: -3600, capable: true),
        Report(
            name: "silent-after-a-failure", receivedSecondsAgo: 7 * 86_400,
            observations: [observation(state: .unhealthy)], capable: false),
        Report(
            name: "nothing-about-the-resolver",
            observations: [observation(affects: [.overlayNetworking])], capable: false),
        Report(name: "unhealthy", observations: [observation(state: .unhealthy)], capable: false),
        Report(name: "starting", observations: [observation(state: .starting)], capable: false),
        Report(
            name: "incompatible", observations: [observation(compatibility: .incompatible)], capable: false),
        Report(name: "disabled", observations: [observation(desired: .disabled)], capable: false),
        Report(
            name: "one-of-two-failed", observations: [observation(), observation(.coredns, state: .unhealthy)],
            capable: false),
    ]

    @Test("The site and fleet queries name exactly the agents the Swift rule refuses")
    func queriesMatchSwiftRule() async throws {
        try await withApp { app, builder, organization in
            let site = Site(name: "dc-mixed", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let siteID = try site.requireID()
            let other = Site(name: "dc-other", organizationScope: .organization(try organization.requireID()))
            try await other.save(on: app.db)
            let otherID = try other.requireID()

            let instant = try await ClusterClock.read(on: app.db)
            for report in Self.reports {
                try await builder.createAgent(
                    named: report.name, resolverCapable: report.resolverCapable,
                    dependencyObservations: report.observations,
                    dependencyObservationsReceivedAt: report.receivedSecondsAgo.map {
                        instant.date.addingTimeInterval(-$0)
                    },
                    siteID: siteID)
            }
            try await builder.createAgent(named: "elsewhere", siteID: otherID)

            let expected = Self.reports.filter { !$0.capable }.map(\.name).sorted()
            let refusedInSwift = try await Agent.query(on: app.db)
                .filter(\.$site.$id == siteID)
                .all()
                .filter { agent in
                    guard let receivedAt = agent.dependencyObservationsReceivedAt else { return true }
                    return !agent.effectiveResolverCapable(at: .testing(receivedAt))
                }
                .map(\.name)
                .sorted()
            #expect(refusedInSwift == expected)

            #expect(try await ResolverCapability.incapableAgentNames(inSite: siteID, on: app.db) == expected)
            #expect(
                try await ResolverCapability.incapableAgentNames(inSite: siteID, limit: 2, on: app.db)
                    == Array(expected.prefix(2)))
            let index = try await ResolverCapability.index(on: app.db)
            #expect(index.incapableAgentNames(forSite: siteID) == expected)
            #expect(index.incapableAgentNames(forSite: otherID) == ["elsewhere"])
            // A site with nothing holding it back is capable, not unknown.
            #expect(index.incapableAgentNames(forSite: UUID()).isEmpty)
        }
    }

    @Test("A site whose agents all report a working resolver has nothing holding it back")
    func capableSiteNamesNobody() async throws {
        try await withApp { app, builder, organization in
            let site = Site(name: "dc-ready", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let siteID = try site.requireID()
            for name in ["ready-1", "ready-2"] {
                try await builder.createAgent(
                    named: name, resolverCapable: true, dependencyObservations: [Self.observation()],
                    dependencyObservationsReceivedAt: try await ClusterClock.read(on: app.db).date,
                    siteID: siteID)
            }

            #expect(try await ResolverCapability.incapableAgentNames(inSite: siteID, on: app.db).isEmpty)

            // The kept verdict follows the next report, in both directions.
            let agent = try #require(try await Agent.query(on: app.db).filter(\.$name == "ready-1").first())
            for (state, names) in [(NodeDependencyFunctionalState.unhealthy, ["ready-1"]), (.healthy, [])] {
                agent.dependencyObservations = [Self.observation(state: state)]
                try await agent.save(on: app.db)
                #expect(try await ResolverCapability.incapableAgentNames(inSite: siteID, on: app.db) == names)
            }
        }
    }

    private func withApp(
        _ test: (Application, TestDataBuilder, Organization) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            try await test(app, builder, try await builder.createOrganization(name: "Resolver Org"))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private static func observation(
        _ id: NodeDependencyID = .ovnOvs,
        desired: NodeDependencyDesiredState = .required,
        compatibility: NodeDependencyCompatibility = .compatible,
        state: NodeDependencyFunctionalState = .healthy,
        affects: [NodeCapability] = [.overlayNetworking, .networkResolver]
    ) -> NodeDependencyObservation {
        let failed = state == .unhealthy
        return NodeDependencyObservation(
            id: id, role: id == .libvirt ? .compute : .networking, desiredState: desired,
            ownership: .observeOnly, supervisorState: .active, compatibility: compatibility,
            functionalState: state, checkedAt: Date(), lastHealthyAt: failed ? nil : Date(),
            reason: failed ? .init(code: .functionalProbeFailed, message: "test failure") : nil,
            consecutiveFailures: failed ? 2 : 0, affectedCapabilities: affects)
    }
}
