import AppTestSupport
import Fluent
import Foundation
import SQLKit
import StratoShared
import Synchronization
import Testing
import Vapor

@testable import App

/// Automatic updates on several hosts at once (#2274): who goes first, who may
/// restart together, and what stops the rollout.
@Suite("Agent updates on several hosts at once", .serialized, .postgresFixture)
struct AgentUpdateWindowTests {
    private static let target = "1.4.0"
    private static let artifact = ResolvedAgentArtifact(
        url: "https://releases.example/v1.4.0/strato-linux-x86_64.tar.gz",
        sha256: String(repeating: "cd", count: 32), kind: .tarball, tarballMember: "strato-agent")

    private struct Fleet {
        let app: Application
        let builder: TestDataBuilder
        let scope: OrganizationScope
        var now = Date(timeIntervalSince1970: 1_800_000_000)

        func site(_ name: String) async throws -> Site {
            try await builder.createSite(name: name, organizationScope: scope)
        }

        @discardableResult
        func host(
            _ name: String, in site: Site, architecture: CPUArchitecture = .x86_64, isController: Bool = false
        ) async throws -> Agent {
            let agent = try await builder.createAgent(
                named: name, architecture: architecture, lastHeartbeat: now, siteID: site.requireID(),
                organizationScope: scope)
            agent.operatingSystem = "linux"
            agent.autoUpdate = true
            try await agent.save(on: app.db)
            if isController {
                site.$networkControllerAgent.id = try agent.requireID()
                try await site.save(on: app.db)
            }
            return agent
        }

        /// As if this host had been updated before, and passed.
        func prove(_ agent: Agent) async throws {
            agent.version = AgentUpdateWindowTests.target
            agent.updateVerifiedVersion = AgentUpdateWindowTests.target
            try await agent.save(on: app.db)
        }

        func sweep() async {
            await AgentUpdateWindowTests.sweep(app.agentMaintenance, at: now)
        }

        /// The names of the hosts that are being updated.
        func updating() async throws -> [String] {
            try await Agent.query(on: app.db).filter(\.$updateDesiredVersion != nil)
                .filter(\.$updateFailureReason == nil).sort(\.$name).all().map(\.name)
        }

        func reload(_ agent: Agent) async throws -> Agent {
            try #require(try await Agent.find(agent.requireID(), on: app.db))
        }

        /// Half a minute passes. Every host reports, and those with an update are
        /// back with the new version.
        mutating func tick() async throws {
            now += 30
            try await app.db.requireSQL().raw(
                """
                UPDATE agents SET last_heartbeat = \(bind: now), dependency_observations_received_at = \(bind: now),
                    update_inventory_received_at = \(bind: now),
                    update_target_registered_at = COALESCE(update_target_registered_at,
                        CASE WHEN update_desired_version IS NOT NULL THEN \(bind: now)::timestamptz END),
                    version = COALESCE(update_desired_version, version)
                WHERE update_failure_reason IS NULL
                """
            ).run()
            await sweep()
        }
    }

    /// Each sweep gets a store of its own, so that none is skipped for the lock.
    private static func sweep(_ loop: AgentMaintenanceLoop, at date: Date) async {
        let app = await loop.app
        app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
        await loop.sweepAgentAutoUpdates(at: .testing(date), currentInstant: { _ in .testing(date) })
    }

    private func withFleet(
        _ limits: AgentUpdateLimits, _ test: (inout Fleet) async throws -> Void
    ) async throws {
        try await withApp { app in
            await app.agentMaintenance.setAutoUpdateTargetForTesting(Self.target)
            await app.agentMaintenance.setAutoUpdateLimitsForTesting(limits)
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in Self.artifact }
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Fleet")
            var fleet = Fleet(app: app, builder: builder, scope: .organization(try organization.requireID()))
            try await test(&fleet)
        }
    }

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

    @Test("One host tries a release out alone before the others follow together")
    func oneHostGoesFirst() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 3, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            for name in ["a", "b", "c", "d", "e"] { try await fleet.host(name, in: site) }

            await fleet.sweep()
            #expect(try await fleet.updating() == ["a"])
            // It is back at once, and has to stay healthy for a minute.
            for _ in 0..<2 {
                try await fleet.tick()
                #expect(try await fleet.updating() == ["a"])
            }
            try await fleet.tick()
            #expect(try await fleet.updating() == ["b", "c", "d"])
        }
    }

    @Test("The network controller of a site doesn't try a release out if another host can")
    func controllerDoesNotGoFirst() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 3, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            try await fleet.host("a", in: site, isController: true)
            try await fleet.host("b", in: site)
            await fleet.sweep()
            #expect(try await fleet.updating() == ["b"])
        }
    }

    @Test("Two network controllers never restart together")
    func controllersTakeTurns() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 5, sitePercent: 100)) { fleet in
            let first = try await fleet.site("one")
            let second = try await fleet.site("two")
            try await fleet.prove(try await fleet.host("0", in: first))
            try await fleet.host("a", in: first, isController: true)
            try await fleet.host("b", in: second, isController: true)
            try await fleet.host("c", in: second)
            await fleet.sweep()
            #expect(try await fleet.updating() == ["a", "c"])
        }
    }

    @Test("A site gives up no more than its share of hosts, but always one")
    func siteShare() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 10, sitePercent: 30)) { fleet in
            let large = try await fleet.site("large")
            let small = try await fleet.site("small")
            try await fleet.prove(try await fleet.host("0", in: large))
            for name in ["a", "b", "c", "d", "e", "f"] { try await fleet.host(name, in: large) }
            for name in ["x", "y"] { try await fleet.host(name, in: small) }
            await fleet.sweep()
            #expect(try await fleet.updating() == ["a", "b", "x"])
        }
    }

    @Test("A failed update starts no more, lets the others finish, and goes on once it is cancelled")
    func failureStopsNewUpdates() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 2, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            try await fleet.prove(try await fleet.host("0", in: site))
            let failing = try await fleet.host("a", in: site)
            let other = try await fleet.host("b", in: site)
            try await fleet.host("c", in: site)
            await fleet.sweep()
            #expect(try await fleet.updating() == ["a", "b"])

            let failed = try await fleet.reload(failing)
            failed.recordUpdateFailure("checksum mismatch")
            try await failed.save(on: fleet.app.db)
            for _ in 0..<5 { try await fleet.tick() }
            #expect(try await fleet.updating() == [])
            #expect(try await fleet.reload(other).updateVerifiedVersion == Self.target)

            let cancelled = try await fleet.reload(failing)
            cancelled.clearUpdateAssignment()
            cancelled.autoUpdate = false
            try await cancelled.save(on: fleet.app.db)
            try await fleet.tick()
            #expect(try await fleet.updating() == ["c"])
        }
    }

    @Test("If the first host fails, the next one tries the release out alone again")
    func failedFirstHostProvesNothing() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 3, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            let first = try await fleet.host("a", in: site)
            for name in ["b", "c"] { try await fleet.host(name, in: site) }
            await fleet.sweep()
            let failed = try await fleet.reload(first)
            // It runs the new version, and an operator looked at it.
            failed.version = Self.target
            failed.clearUpdateAssignment()
            try await failed.save(on: fleet.app.db)
            await fleet.sweep()
            #expect(try await fleet.updating() == ["b"])
        }
    }

    @Test("The first host of another platform goes alone among its own")
    func eachPlatformIsTriedOut() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 4, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            try await fleet.prove(try await fleet.host("0", in: site))
            for name in ["a", "b"] { try await fleet.host(name, in: site, architecture: .arm64) }
            for name in ["x", "y"] { try await fleet.host(name, in: site) }
            await fleet.sweep()
            #expect(try await fleet.updating() == ["a", "x", "y"])
        }
    }

    @Test("A host that ran a release proves it only at that release and with the release's own artifact")
    func whatProvesARelease() async throws {
        try await withFleet(AgentUpdateLimits(hosts: 3, sitePercent: 100)) { fleet in
            let site = try await fleet.site("one")
            let agent = try await fleet.host("a", in: site)
            for name in ["b", "c"] { try await fleet.host(name, in: site) }
            agent.assignUpdate(
                version: Self.target, source: .manual, artifact: Self.artifact, at: .testing(fleet.now))
            try await agent.save(on: fleet.app.db)
            for _ in 0..<3 { try await fleet.tick() }
            #expect(try await fleet.reload(agent).version == Self.target)
            #expect(try await fleet.reload(agent).updateVerifiedVersion == nil)
            #expect(try await fleet.updating() == ["b"])

            // Proven once, but at another version since.
            let window = AgentUpdateLimits(hosts: 3)
            let row = try await fleet.reload(agent)
            row.updateVerifiedVersion = Self.target
            row.version = "1.3.0"
            try await row.save(on: fleet.app.db)
            #expect(
                try await AgentUpdateWindow.load(target: Self.target, limits: window, on: fleet.app.db)
                    .provenPlatforms.isEmpty)
            row.version = "v\(Self.target)"
            try await row.save(on: fleet.app.db)
            #expect(
                try await AgentUpdateWindow.load(target: Self.target, limits: window, on: fleet.app.db)
                    .provenPlatforms.count == 1)
        }
    }

    @Test("An update that starts meanwhile takes its place, by hand or from another replica", arguments: [false, true])
    func placesAreCountedAgain(byReplica: Bool) async throws {
        try await withFleet(AgentUpdateLimits(hosts: 2, sitePercent: 100)) { fleet in
            let app = fleet.app
            let now = fleet.now
            let site = try await fleet.site("one")
            try await fleet.prove(try await fleet.host("0", in: site))
            for name in ["a", "b", "c", "d"] { try await fleet.host(name, in: site) }

            // Without Valkey both replicas get the sweep's lock.
            let replica = AgentMaintenanceLoop(app: app, interval: .seconds(3600))
            await replica.setAutoUpdateTargetForTesting(Self.target)
            await replica.setAutoUpdateLimitsForTesting(AgentUpdateLimits(hosts: 2, sitePercent: 100))
            let isFirst = Mutex(true)
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in
                let interferes = isFirst.withLock { value in
                    defer { value = false }
                    return value
                }
                guard interferes else { return Self.artifact }
                if byReplica {
                    await Self.sweep(replica, at: now)
                } else {
                    for agent in try await Agent.query(on: app.db).filter(\.$name ~~ ["c", "d"]).all() {
                        agent.assignUpdate(version: Self.target, source: .manual, at: .testing(now))
                        try await agent.save(on: app.db)
                    }
                }
                return Self.artifact
            }
            await fleet.sweep()
            #expect(try await fleet.updating() == (byReplica ? ["a", "b"] : ["c", "d"]))
        }
    }

    @Test("A fleet is updated within the limits at all times, and faster with more at once")
    func wholeFleet() async throws {
        var ticks: [Int: Int] = [:]
        for hosts in [1, 4] {
            try await withFleet(AgentUpdateLimits(hosts: hosts, sitePercent: 40)) { fleet in
                var controllers: Set<String> = []
                var siteOfHost: [String: Int] = [:]
                for index in 0..<3 {
                    let site = try await fleet.site("site-\(index)")
                    for number in 0..<5 {
                        let name = "host-\(number)-\(index)"
                        try await fleet.host(name, in: site, isController: number == 1)
                        siteOfHost[name] = index
                        if number == 1 { controllers.insert(name) }
                    }
                }
                await fleet.sweep()
                var count = 0
                while true {
                    let updating = try await fleet.updating()
                    if updating.isEmpty { break }
                    count += 1
                    try #require(count < 100)
                    #expect(updating.count <= hosts)
                    #expect(updating.count { controllers.contains($0) } <= 1)
                    #expect(Dictionary(grouping: updating, by: { siteOfHost[$0] }).values.allSatisfy { $0.count <= 2 })
                    try await fleet.tick()
                }
                ticks[hosts] = count
                let behind = try await Agent.query(on: fleet.app.db).filter(\.$version != Self.target).count()
                #expect(behind == 0)
            }
        }
        #expect(ticks[1] == 45)
        #expect(try #require(ticks[4]) <= 18)
    }

    @Test("One host at a time is the default, and impossible numbers are refused")
    func settings() async throws {
        let defaults = try await ControlPlaneConfiguration.load(environmentVariables: [:], for: .testing)
        #expect(AgentUpdateLimits(configuration: defaults) == .serial)
        let several = try await ControlPlaneConfiguration.load(
            environmentVariables: ["AGENT_UPDATE_HOSTS_AT_ONCE": "8", "AGENT_UPDATE_SITE_PERCENT": "25"],
            for: .testing)
        #expect(AgentUpdateLimits(configuration: several) == AgentUpdateLimits(hosts: 8, sitePercent: 25))
        for key in ["AGENT_UPDATE_HOSTS_AT_ONCE", "AGENT_UPDATE_SITE_PERCENT"] {
            await #expect(throws: (any Error).self) {
                try await ControlPlaneConfiguration.load(environmentVariables: [key: "0"], for: .testing)
            }
        }
    }
}
