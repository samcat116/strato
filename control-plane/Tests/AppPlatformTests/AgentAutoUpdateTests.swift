import Fluent
import StratoShared
import Synchronization
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Declarative agent auto-update (issue #434): the health-gated rollout
/// sweep, the desired-state assembly that carries the assignment, the
/// observed-report path that lands agent-reported blockers/failures on the
/// row, and the PATCH toggle.
@Suite("Agent Auto-Update Rollout Tests", .serialized, .postgresFixture)
final class AgentAutoUpdateTests {

    private static let target = "1.4.0"
    private static let validDigest = String(repeating: "cd", count: 32)

    private static let stubArtifact = ResolvedAgentArtifact(
        url: "https://releases.example/v1.4.0/strato-linux-x86_64.tar.gz",
        sha256: validDigest,
        kind: .tarball,
        tarballMember: "strato-agent"
    )

    private func withAutoUpdateApp(
        _ test: (Application, TestDataBuilder, Organization, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            // Test processes have no STRATO_VERSION/AGENT_TARGET_VERSION, so
            // the compiled-in target is nil; inject one, plus an artifact
            // resolver that never leaves the process.
            await app.agentMaintenance.setAutoUpdateTargetForTesting(Self.target)
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in Self.stubArtifact }

            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "autoupdateadmin",
                email: "autoupdate@example.com",
                displayName: "Auto Update Admin",
                isSystemAdmin: true
            )
            let org = try await builder.createOrganization(name: "Auto Update Org")
            try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")
            let token = try await admin.generateAPIKey(on: app.db)

            try await test(app, builder, org, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    private actor SweepClock {
        let evaluation: ClusterInstant
        let assignment: ClusterInstant
        var reads = 0

        init(evaluation: ClusterInstant, assignment: ClusterInstant) {
            self.evaluation = evaluation
            self.assignment = assignment
        }

        func read() -> ClusterInstant {
            defer { reads += 1 }
            return reads == 0 ? evaluation : assignment
        }
    }

    /// The sweep lock's TTL outlives back-to-back test sweeps; give each
    /// sweep call a fresh in-memory coordination store so none is skipped.
    private func sweep(
        _ app: Application,
        at instant: ClusterInstant = .testing(Date()),
        assignmentAt assignmentInstant: ClusterInstant? = nil
    ) async {
        app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
        let clock = SweepClock(evaluation: instant, assignment: assignmentInstant ?? instant)
        await app.agentMaintenance.sweepAgentAutoUpdates(
            at: instant,
            currentInstant: { _ in await clock.read() })
    }

    @discardableResult
    private func makeAgent(
        app: Application,
        org: Organization,
        name: String,
        version: String = "1.0.0",
        autoUpdate: Bool = true,
        online: Bool = true,
        operatingSystem: String? = "linux"
    ) async throws -> Agent {
        let agent = try await TestDataBuilder(db: app.db).createAgent(
            named: name,
            hostname: "\(name).example",
            version: version,
            status: online ? .online : .offline,
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 16_000_000_000, availableMemory: 16_000_000_000,
                totalDisk: 100_000_000_000, availableDisk: 100_000_000_000
            ),
            architecture: .x86_64,
            lastHeartbeat: online ? Date() : Date(timeIntervalSinceNow: -3600),
            organizationScope: .organization(try org.requireID()))
        agent.operatingSystem = operatingSystem
        agent.autoUpdate = autoUpdate
        try await agent.save(on: app.db)
        return agent
    }

    /// For what an agent's model decides by itself.
    private func unsavedAgent() -> Agent {
        Agent(
            id: UUID(), name: "aa-agent", hostname: "aa-agent.example", version: "1.0.0", siteID: UUID(),
            status: .online,
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 16_000_000_000, availableMemory: 16_000_000_000,
                totalDisk: 100_000_000_000, availableDisk: 100_000_000_000),
            architecture: .x86_64)
    }

    private func reload(_ agent: Agent, on app: Application) async throws -> Agent {
        let row = try await Agent.find(agent.requireID(), on: app.db)
        return try #require(row)
    }

    /// Pin a bystander's heartbeat to a test's truncated `now`. `makeAgent` stamps
    /// `Date()`, which lands after `floor(now) + 1` whenever creating the agents
    /// crosses a second boundary; `isOnline` rejects that future heartbeat, so a
    /// sweep at `now + 1` would treat the agent as offline and skip it.
    private func pinHeartbeat(_ agent: Agent, at date: Date, on app: Application) async throws {
        agent.lastHeartbeat = date
        try await agent.save(on: app.db)
    }

    /// Model the target registration plus a later clean inventory/health report.
    private func targetHealth(_ agent: Agent, at date: Date, register: Bool = false) {
        if register { agent.updateTargetRegisteredAt = date }
        agent.lastHeartbeat = date
        agent.dependencyObservationsReceivedAt = date
        agent.updateInventoryReceivedAt = date
    }

    private func verifyTarget(_ agent: Agent, on app: Application) async throws {
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
        self.targetHealth(agent, at: start, register: true)
        try await agent.save(on: app.db)
        await self.sweep(app, at: .testing(start))
        let row = try await self.reload(agent, on: app)
        let end = start.addingTimeInterval(AgentMaintenanceLoop.autoUpdateVerificationSeconds)
        self.targetHealth(row, at: end)
        try await row.save(on: app.db)
        await self.sweep(app, at: .testing(end), assignmentAt: .testing(Date()))
    }

    // MARK: - Rollout sweep

    @Test(
        "assignment respects changes during artifact resolution",
        arguments: ["manual", "withdraw", "offline", "updated", "platform", "removed"])
    func assignmentRace(change: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "audit-agent")
            let id = try agent.requireID()
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in
                let current = try #require(try await Agent.find(id, on: app.db))
                switch change {
                case "manual":
                    current.assignUpdate(version: "operator-target", source: .manual, at: .testing(Date()))
                case "withdraw": current.autoUpdate = false
                case "updated": current.version = Self.target
                case "platform": current.operatingSystem = "macos"
                case "removed":
                    try await current.delete(on: app.db)
                    return Self.stubArtifact
                default: current.administrativelyOffline = true
                }
                try await current.save(on: app.db)
                return Self.stubArtifact
            }
            await self.sweep(app)
            if change == "removed" {
                #expect(try await Agent.find(id, on: app.db) == nil)
            } else {
                let row = try await self.reload(agent, on: app)
                #expect(row.updateDesiredVersion == (change == "manual" ? "operator-target" : nil))
            }
        }
    }

    @Test("the sweep judges heartbeat freshness with the cluster clock")
    func heartbeatFreshnessUsesClusterClock() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let instant = ClusterInstant.testing(Date(timeIntervalSince1970: 1_000))
            let agent = try await self.makeAgent(
                app: app, org: org, name: "clock-agent")
            agent.lastHeartbeat = instant.date.addingTimeInterval(-1)
            try await agent.save(on: app.db)

            await self.sweep(app, at: instant)

            let stored = try await self.reload(agent, on: app)
            #expect(stored.updateDesiredVersion == Self.target)
            #expect(stored.updateAttemptedAt == instant.date)
        }
    }

    @Test("a rollout assignment starts from a fresh database instant")
    func assignmentUsesFreshDatabaseInstant() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let assignmentInstant = try await ClusterClock.read(on: app.db)
            let tickInstant = ClusterInstant.testing(
                assignmentInstant.date.addingTimeInterval(-300))
            let agent = try await self.makeAgent(
                app: app, org: org, name: "fresh-assignment-agent")
            agent.lastHeartbeat = assignmentInstant.date.addingTimeInterval(-1)
            try await agent.save(on: app.db)

            // With no assignments to verify, the first read is for eligibility.
            // A second read after artifact resolution must date the assignment.
            let clock = SweepClock(
                evaluation: .testing(assignmentInstant.date.addingTimeInterval(-0.5)), assignment: assignmentInstant)
            app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
            await app.agentMaintenance.sweepAgentAutoUpdates(
                at: tickInstant, currentInstant: { _ in await clock.read() })

            let stored = try await self.reload(agent, on: app)
            #expect(stored.updateDesiredVersion == Self.target)
            #expect(stored.updateAttemptedAt == assignmentInstant.date)
        }
    }

    @Test("delayed ticks accept newer reports while genuinely future receipts fail", arguments: [false, true])
    func delayedTickWithNewReport(futureDated: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            let reportInstant = try await ClusterClock.read(on: app.db)
            let start = reportInstant.date.addingTimeInterval(-61)
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(start.addingTimeInterval(-1)))
            first.version = Self.target
            first.updateTargetRegisteredAt = start
            first.updateVerificationStartedAt = start
            self.targetHealth(first, at: reportInstant.date.addingTimeInterval(futureDated ? 300 : 0))
            try await first.save(on: app.db)

            // The tick predates this report, as when previous awaited sweeps
            // delay update classification. The production clock must be read
            // after the candidate query; no sleep or wall-clock skew is needed.
            app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
            await app.agentMaintenance.sweepAgentAutoUpdates(
                at: .testing(reportInstant.date.addingTimeInterval(-20)))
            let row = try await self.reload(first, on: app)
            if futureDated {
                #expect(row.updateFailureReason?.contains("stale") == true)
                #expect(row.updateDesiredVersion == Self.target)
                #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
            } else {
                #expect(row.updateFailureReason == nil)
                #expect(row.updateDesiredVersion == nil)
                #expect(try await self.reload(second, on: app).updateDesiredVersion == Self.target)
            }
        }
    }

    @Test("the sweep assigns exactly one agent at a time, in name order")
    func assignsOneAgentAtATime() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")

            await self.sweep(app)

            let firstRow = try await self.reload(first, on: app)
            let secondRow = try await self.reload(second, on: app)
            #expect(firstRow.updateDesiredVersion == Self.target)
            #expect(firstRow.updateAttemptedAt != nil)
            #expect(secondRow.updateDesiredVersion == nil)

            // A second pass while the first agent is still converging must
            // not advance.
            await self.sweep(app)
            let secondRowAgain = try await self.reload(second, on: app)
            #expect(secondRowAgain.updateDesiredVersion == nil)
        }
    }

    @Test("the rollout advances only after the assigned agent re-registers at the target")
    func advancesOnConvergence() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")

            await self.sweep(app)

            // The agent restarts into the new build and re-registers with a
            // v-prefixed tag — canonical comparison must count that as
            // converged.
            let firstRow = try await self.reload(first, on: app)
            firstRow.version = "v\(Self.target)"
            try await firstRow.save(on: app.db)

            try await self.verifyTarget(firstRow, on: app)

            let firstAfter = try await self.reload(first, on: app)
            let secondAfter = try await self.reload(second, on: app)
            #expect(firstAfter.updateDesiredVersion == nil)
            #expect(firstAfter.updateAttemptedAt == nil)
            #expect(secondAfter.updateDesiredVersion == Self.target)
        }
    }

    // MARK: - Host setup

    private static func hostSetup(_ changes: HostSetupChange..., makesChanges: Bool = true) -> HostSetupReport {
        HostSetupReport(mode: "managed", changes: changes, makesChanges: makesChanges)
    }
    private static let coredns = HostSetupChange(id: "coredns", summary: "Update CoreDNS.")
    private static let packages = HostSetupChange(id: "packages", summary: "Install swtpm.", needsOperator: true)

    @Test("hosts that lack something get their turn one at a time, once every agent runs the target")
    func hostSetupTurns() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            var agents: [Agent] = []
            // Only the first and the last lack something that Strato may do.
            for (name, setup, autoUpdate) in [
                ("aa", Self.hostSetup(Self.coredns), true),
                ("bb", Self.hostSetup(Self.packages), true),
                ("cc", Self.hostSetup(Self.coredns, makesChanges: false), true),
                ("dd", HostSetupReport(mode: "external", changes: [Self.coredns], makesChanges: true), true),
                ("ee", Self.hostSetup(Self.coredns), false),
                ("ff", Self.hostSetup(Self.coredns), true),
            ] {
                let agent = try await self.makeAgent(
                    app: app, org: org, name: name, version: "v\(Self.target)", autoUpdate: autoUpdate)
                agent.hostSetup = setup
                try await agent.save(on: app.db)
                agents.append(agent)
            }
            func assigned() async throws -> [String] {
                var names: [String] = []
                for agent in agents where try await self.reload(agent, on: app).updateDesiredVersion != nil {
                    names.append(agent.name)
                }
                return names
            }
            func permission(_ agent: Agent) async throws -> HostSetupPermission? {
                let sync = try await app.desiredStateAssembler.assemble(agentId: agent.requireID().uuidString)
                #expect(!sync.hasDesiredAgentUpdate)
                return sync.hasHostSetupPermission ? sync.hostSetupPermission : nil
            }

            await self.sweep(app)
            #expect(try await assigned() == ["aa"])
            let first = try await self.reload(agents[0], on: app)
            #expect(first.updateAssignmentSource == .rollout)
            #expect(try await permission(first)?.assignedAtMs == first.updateAssignedAtMs)
            #expect(try await permission(agents[5]) == nil)

            // A healthy agent isn't enough while its host still lacks something.
            try await self.verifyTarget(first, on: app)
            #expect(try await assigned() == ["aa"])
            #expect(try await self.reload(first, on: app).updateVerificationStartedAt == nil)

            let done = try await self.reload(first, on: app)
            done.hostSetup = Self.hostSetup(Self.packages)
            try await done.save(on: app.db)
            try await self.verifyTarget(done, on: app)
            #expect(try await assigned() == ["ff"])
        }
    }

    @Test("an agent that is behind goes before a host that is")
    func updatesBeforeHostSetup() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let current = try await self.makeAgent(app: app, org: org, name: "aa", version: Self.target)
            current.hostSetup = Self.hostSetup(Self.coredns)
            try await current.save(on: app.db)
            let old = try await self.makeAgent(app: app, org: org, name: "bb")
            await self.sweep(app)
            #expect(try await self.reload(current, on: app).updateDesiredVersion == nil)
            #expect(try await self.reload(old, on: app).updateDesiredVersion == Self.target)
        }
    }

    @Test("a host whose setup never finishes stops the rollout, but gets longer than an agent")
    func hostSetupBudget() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa", version: Self.target)
            let next = try await self.makeAgent(app: app, org: org, name: "bb", version: Self.target)
            for row in [agent, next] {
                row.hostSetup = Self.hostSetup(Self.coredns)
                try await row.save(on: app.db)
            }
            let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
            for row in [agent, next] { try await self.pinHeartbeat(row, at: start, on: app) }
            await self.sweep(app, at: .testing(start))

            for (delay, fails) in [
                (AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60, false),
                (AgentMaintenanceLoop.hostSetupBudgetSeconds + 60, true),
            ] {
                let now = start.addingTimeInterval(delay)
                let row = try await self.reload(agent, on: app)
                self.targetHealth(row, at: now)
                try await row.save(on: app.db)
                try await self.pinHeartbeat(try await self.reload(next, on: app), at: now, on: app)
                await self.sweep(app, at: .testing(now))
                let after = try await self.reload(agent, on: app)
                #expect(after.updateDesiredVersion == Self.target)
                #expect((after.updateFailureReason?.contains("didn't set its host up") == true) == fails)
                #expect((after.hostSetupPermission == nil) == fails)
                #expect(try await self.reload(next, on: app).updateDesiredVersion == nil)
            }
        }
    }

    @Test("verification has its full time after a long host setup")
    func verificationAfterLongHostSetup() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa", version: Self.target)
            agent.hostSetup = Self.hostSetup(Self.coredns)
            try await agent.save(on: app.db)
            let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
            try await self.pinHeartbeat(agent, at: start, on: app)
            await self.sweep(app, at: .testing(start))
            let assigned = try await self.reload(agent, on: app).updateAssignedAtMs

            let done = AgentMaintenanceLoop.hostSetupBudgetSeconds - 60
            for (delay, isChanging, converged) in [
                (done - 60, true, false), (done, false, false), (done + 30, false, false), (done + 120, false, true),
            ] {
                let now = start.addingTimeInterval(delay)
                let row = try await self.reload(agent, on: app)
                row.hostSetup = isChanging ? Self.hostSetup(Self.coredns) : Self.hostSetup()
                self.targetHealth(row, at: now)
                try await row.save(on: app.db)
                await self.sweep(app, at: .testing(now))
                let after = try await self.reload(agent, on: app)
                #expect(after.updateFailureReason == nil)
                #expect(after.updateDesiredVersion == (converged ? nil : Self.target))
                // The new clock doesn't look like another try to the agent.
                #expect(after.updateAssignedAtMs == (converged ? nil : assigned))
            }
        }
    }

    @Test("an agent that sets its host up before the swap isn't parked, and the rollout waits for it")
    func activeHostSetupIsNotParked() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            await self.sweep(app)
            // The download took most of the health budget.
            let assigned = try await self.reload(first, on: app)
            assigned.updateAttemptedAt = Date(timeIntervalSinceNow: -500)
            try await assigned.save(on: app.db)

            let status = ObservedAgentUpdateStatus(
                targetVersion: Self.target, disposition: ObservedAgentUpdateStatus.dispositionSettingUpHost,
                reason: "\(Self.target) is making changes on this host first")
            await app.agentService.applyObservedStateReport(
                try self.report(from: first, status: status), fromAgentKey: first.identity.key)
            let started = try #require(try await self.reload(first, on: app).updateAttemptedAt)
            #expect(started.timeIntervalSinceNow > -60)

            let budget =
                AgentMaintenanceLoop.hostSetupBudgetSeconds + AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds
            for (delay, fails) in [(budget - 60, false), (budget + 60, true)] {
                let now = started.addingTimeInterval(delay)
                for row in [first, second] {
                    try await self.pinHeartbeat(try await self.reload(row, on: app), at: now, on: app)
                }
                await self.sweep(app, at: .testing(now))
                let after = try await self.reload(first, on: app)
                #expect(after.updateDesiredVersion == Self.target)
                #expect(after.updateAttemptedAt != nil)
                #expect((after.updateFailureReason?.contains("started to set its host up") == true) == fails)
                #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
            }
        }
    }

    @Test("a parked agent may change its host only while no other agent has its turn")
    func parkedAgentWaitsForItsTurn() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let parked = try await self.makeAgent(app: app, org: org, name: "aa")
            let other = try await self.makeAgent(app: app, org: org, name: "bb")
            func permissions() async throws -> [Bool] {
                try await [
                    self.reload(parked, on: app).hostSetupPermission != nil,
                    self.reload(other, on: app).hostSetupPermission != nil,
                ]
            }
            await self.sweep(app)
            #expect(try await permissions() == [true, false])

            // Blocked for too long: the rollout goes on with the next one.
            let row = try await self.reload(parked, on: app)
            row.updateBlockedReason = "2 reconcile work item(s) are in flight"
            row.updateAttemptedAt = Date(
                timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            try await row.save(on: app.db)
            await self.sweep(app)
            // It may have started just now, so the next one waits for another sweep.
            #expect(try await permissions() == [false, false])
            await self.sweep(app)
            #expect(try await permissions() == [false, true])

            // It comes back with the target version while the other one is at it. Its
            // update doesn't wait for its host, which gets a turn of its own later.
            let returned = try await self.reload(parked, on: app)
            returned.version = Self.target
            returned.updateAttemptedAt = Date()
            returned.hostSetup = Self.hostSetup(Self.coredns)
            #expect(!returned.awaitsHostSetup)
            #expect(returned.hostSetupPermission == nil)
            try await returned.save(on: app.db)
            await self.sweep(app)
            #expect(try await permissions() == [false, true])

            // The other one is done, so this one may.
            let done = try await self.reload(other, on: app)
            done.version = Self.target
            done.clearUpdateAssignment()
            try await done.save(on: app.db)
            await self.sweep(app)
            #expect(try await permissions() == [true, false])
            #expect(try await self.reload(parked, on: app).awaitsHostSetup)
        }
    }

    @Test("a parked agent hands its turn over when another host needs one")
    func parkedAgentHandsTurnOver() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let parked = try await self.makeAgent(app: app, org: org, name: "aa")
            await self.sweep(app)
            let row = try await self.reload(parked, on: app)
            row.updateBlockedReason = "2 reconcile work item(s) are in flight"
            row.updateAttemptedAt = Date(
                timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            try await row.save(on: app.db)
            for _ in 0..<2 { await self.sweep(app) }
            #expect(try await self.reload(parked, on: app).hostSetupPermission != nil)

            let other = try await self.makeAgent(app: app, org: org, name: "bb", version: Self.target)
            other.hostSetup = Self.hostSetup(Self.coredns)
            try await other.save(on: app.db)
            await self.sweep(app)
            #expect(try await self.reload(parked, on: app).hostSetupPermission == nil)
            #expect(try await self.reload(other, on: app).hostSetupPermission == nil)

            await self.sweep(app)
            #expect(try await self.reload(parked, on: app).hostSetupPermission == nil)
            #expect(try await self.reload(other, on: app).hostSetupPermission != nil)
        }
    }

    @Test("a parked agent that started on its host just before it lost its turn keeps it")
    func parkedAgentStartsWhileHandingOver() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let parked = try await self.makeAgent(app: app, org: org, name: "aa")
            await self.sweep(app)
            let row = try await self.reload(parked, on: app)
            row.updateBlockedReason = "2 reconcile work item(s) are in flight"
            row.updateAttemptedAt = Date(
                timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            try await row.save(on: app.db)
            for _ in 0..<2 { await self.sweep(app) }
            let other = try await self.makeAgent(app: app, org: org, name: "bb", version: Self.target)
            other.hostSetup = Self.hostSetup(Self.coredns)
            try await other.save(on: app.db)
            await self.sweep(app)

            // Its report was on the way while the sweep took the turn.
            let status = ObservedAgentUpdateStatus(
                targetVersion: Self.target, disposition: ObservedAgentUpdateStatus.dispositionSettingUpHost,
                reason: "making changes")
            await app.agentService.applyObservedStateReport(
                try self.report(from: parked, status: status), fromAgentKey: parked.identity.key)
            await self.sweep(app)
            #expect(try await self.reload(parked, on: app).hostSetupPermission != nil)
            #expect(try await self.reload(other, on: app).hostSetupPermission == nil)
        }
    }

    @Test("a parked agent that starts on its host makes the rollout wait again")
    func parkedAgentSetsUpHost() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            await self.sweep(app)
            let parked = try await self.reload(first, on: app)
            parked.updateAttemptedAt = nil
            parked.updateBlockedReason = "2 reconcile work item(s) are in flight"
            try await parked.save(on: app.db)

            func report(_ disposition: String, _ reason: String) async throws -> Agent {
                let status = ObservedAgentUpdateStatus(
                    targetVersion: Self.target, disposition: disposition, reason: reason)
                await app.agentService.applyObservedStateReport(
                    try self.report(from: first, status: status), fromAgentKey: first.identity.key)
                return try await self.reload(first, on: app)
            }
            let active = try await report(ObservedAgentUpdateStatus.dispositionSettingUpHost, "making changes")
            #expect(active.updateAttemptedAt != nil)
            #expect(active.updateHealthBaseline?.isSettingUpHost == true)
            let blocked = try await report(ObservedAgentUpdateStatus.dispositionBlocked, "in flight")
            #expect(blocked.updateHealthBaseline?.isSettingUpHost == nil)
        }
    }

    @Test("silence past the health budget records a failure and halts the rollout")
    func silenceHaltsRollout() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")

            await self.sweep(app)

            // Backdate the assignment past the budget with no blocked reason
            // reported: the agent went silent. The next one would most likely hit
            // the same bad artifact, unlike after a failed manual assignment.
            let firstRow = try await self.reload(first, on: app)
            #expect(firstRow.updateAssignmentSource == .rollout)
            firstRow.updateAttemptedAt = Date(
                timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            try await firstRow.save(on: app.db)

            await self.sweep(app)

            let firstAfter = try await self.reload(first, on: app)
            #expect(firstAfter.updateFailureReason?.contains("did not re-register") == true)
            // The assignment survives for the operator (and for the agent to
            // converge on if it comes back), but the rollout is halted.
            #expect(firstAfter.updateDesiredVersion == Self.target)

            await self.sweep(app)
            let secondAfter = try await self.reload(second, on: app)
            #expect(secondAfter.updateDesiredVersion == nil)
        }
    }

    @Test("a blocked agent past the budget is parked and the rollout advances without it")
    func blockedAgentIsParked() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")

            await self.sweep(app)

            let firstRow = try await self.reload(first, on: app)
            firstRow.updateBlockedReason = "2 reconcile work item(s) are in flight"
            firstRow.updateAttemptedAt = Date(
                timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            try await firstRow.save(on: app.db)

            await self.sweep(app)

            // Parked: the assignment stays (level-triggered — the agent
            // converges whenever its blocker clears) but no longer gates
            // advancement.
            let firstAfter = try await self.reload(first, on: app)
            #expect(firstAfter.updateDesiredVersion == Self.target)
            #expect(firstAfter.updateAttemptedAt == nil)
            #expect(firstAfter.updateFailureReason == nil)

            await self.sweep(app)
            let secondAfter = try await self.reload(second, on: app)
            #expect(secondAfter.updateDesiredVersion == Self.target)
        }
    }

    @Test("an assignment for a superseded target is reset, failures included")
    func staleTargetIsReset() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.updateDesiredVersion = "1.3.0"
            agent.updateAttemptedAt = Date(timeIntervalSinceNow: -3600)
            agent.updateFailureReason = "did not re-register at 1.3.0"
            try await agent.save(on: app.db)

            await self.sweep(app)

            // The old target's halt must not block the new target: the same
            // pass resets the stale assignment and re-assigns the current one.
            let after = try await self.reload(agent, on: app)
            #expect(after.updateDesiredVersion == Self.target)
            #expect(after.updateFailureReason == nil)
            #expect(after.updateAttemptedAt != nil)
        }
    }

    @Test("offline, unenrolled, and already-converged agents are never assigned")
    func ineligibleAgentsAreSkipped() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let offline = try await self.makeAgent(app: app, org: org, name: "aa-offline", online: false)
            let unenrolled = try await self.makeAgent(app: app, org: org, name: "cc-unenrolled", autoUpdate: false)
            // v-prefixed tag vs bare target: canonical comparison, no update.
            let converged = try await self.makeAgent(app: app, org: org, name: "dd-converged", version: "v1.4.0")

            await self.sweep(app)

            for agent in [offline, unenrolled, converged] {
                let row = try await self.reload(agent, on: app)
                #expect(row.updateDesiredVersion == nil, "\(row.name) must not be assigned")
            }
        }
    }

    // MARK: - Manual assignments (STR-145)

    @Test("a manual assignment is tracked like a rollout one, but never reset as stale")
    func manualAssignmentIsTrackedButNotReset() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            // An operator's "update now" on an agent that isn't even enrolled,
            // pinned to a one-off build the deployment target knows nothing
            // about. The sweep must leave the assignment alone — resetting it
            // as "stale" would cancel the operator's update.
            let manual = try await self.makeAgent(
                app: app, org: org, name: "aa-manual", autoUpdate: false)
            manual.assignUpdate(
                version: "1.9.0-rc1", source: .manual, at: .testing(Date()))
            try await manual.save(on: app.db)

            await self.sweep(app)

            let row = try await self.reload(manual, on: app)
            #expect(row.updateDesiredVersion == "1.9.0-rc1")
            #expect(row.updateAssignmentSource == .manual)

            // And it converges the same way: re-registering at the assigned
            // version clears the assignment.
            row.version = "1.9.0-rc1"
            try await row.save(on: app.db)
            try await self.verifyTarget(row, on: app)
            let converged = try await self.reload(manual, on: app)
            #expect(converged.updateDesiredVersion == nil)
            #expect(converged.updateAssignmentSource == nil)
        }
    }

    @Test("a manual assignment converges even with no deployment target configured")
    func manualAssignmentConvergesWithoutATarget() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            // A dev/main-branch deployment has no target version, so no fleet
            // rollout runs — but that is exactly when explicit-artifact manual
            // updates get used, and their assignment still has to be cleared
            // once the agent comes back on the new build.
            await app.agentMaintenance.setAutoUpdateTargetForTesting(nil)
            let agent = try await self.makeAgent(
                app: app, org: org, name: "aa-manual", autoUpdate: false)
            agent.assignUpdate(
                version: "1.9.0-rc1", source: .manual, at: .testing(Date()))
            try await agent.save(on: app.db)

            await self.sweep(app)
            #expect(try await self.reload(agent, on: app).updateDesiredVersion == "1.9.0-rc1")

            let row = try await self.reload(agent, on: app)
            row.version = "1.9.0-rc1"
            try await row.save(on: app.db)
            try await self.verifyTarget(row, on: app)
            #expect(try await self.reload(agent, on: app).updateDesiredVersion == nil)
        }
    }

    @Test("an in-flight manual update holds the fleet rollout: one agent restarts at a time")
    func manualAssignmentHoldsTheRollout() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let manual = try await self.makeAgent(
                app: app, org: org, name: "aa-manual", autoUpdate: false)
            manual.assignUpdate(
                version: Self.target, source: .manual, at: .testing(Date()))
            try await manual.save(on: app.db)
            let enrolled = try await self.makeAgent(app: app, org: org, name: "bb-enrolled")

            await self.sweep(app)

            #expect(try await self.reload(enrolled, on: app).updateDesiredVersion == nil)
        }
    }

    @Test("a failed manual assignment does not halt the fleet rollout")
    func manualFailureDoesNotHaltTheRollout() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            // The wedge this guards against: an operator updates an agent that
            // isn't enrolled, the agent never comes back, and 600s later the
            // sweep records a failure. If that halted the rollout, no enrolled
            // agent would ever be assigned again — the assignment can't
            // converge (the agent is gone), can't go stale (manual), and can't
            // be re-issued (the endpoint refuses offline agents).
            let manual = try await self.makeAgent(
                app: app, org: org, name: "aa-manual", autoUpdate: false)
            manual.assignUpdate(
                version: "1.9.0-rc1",
                source: .manual,
                artifact: Self.stubArtifact,
                at: .testing(
                    Date(timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))))
            try await manual.save(on: app.db)
            let enrolled = try await self.makeAgent(app: app, org: org, name: "bb-enrolled")

            // First tick records the failure.
            await self.sweep(app)
            let failed = try await self.reload(manual, on: app)
            #expect(failed.updateFailureReason?.contains("did not re-register") == true)
            // The credential does not outlive the update that needed it.
            #expect(failed.updateArtifactOverride == nil)

            // The fleet keeps moving.
            await self.sweep(app)
            #expect(try await self.reload(enrolled, on: app).updateDesiredVersion == Self.target)
        }
    }

    @Test("target-version recovery withdraws the baseline through existing endpoints", arguments: [false, true])
    func targetVersionRecovery(withdrawEnrollment: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(Date()))
            first.version = Self.target
            first.recordUpdateFailure("target inventory degraded")
            try await first.save(on: app.db)
            #expect(try await self.reload(first, on: app).updateHealthBaseline != nil)

            struct Body: Content {
                let artifactUrl: String
                let sha256: String
                let targetVersion: String
                let force: Bool
            }
            try await app.test(.POST, "/api/agents/\(first.id!)/actions/update") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    Body(
                        artifactUrl: Self.stubArtifact.url, sha256: Self.validDigest,
                        targetVersion: Self.target, force: true))
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("already runs"))
            }
            #expect(try await self.reload(first, on: app).updateFailureReason != nil)
            if withdrawEnrollment {
                try await app.test(.PATCH, "/api/agents/\(first.id!)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["autoUpdate": false])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
                #expect(try await self.reload(first, on: app).updateHealthBaseline == nil)
                try await app.test(.PATCH, "/api/agents/\(first.id!)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["autoUpdate": true])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            } else {
                try await app.test(.DELETE, "/api/agents/\(first.id!)/actions/update") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }
            let recovered = try await self.reload(first, on: app)
            #expect(recovered.updateDesiredVersion == nil)
            #expect(recovered.updateFailureReason == nil)
            #expect(recovered.updateHealthBaseline == nil)
            await self.sweep(app)
            #expect(try await self.reload(first, on: app).updateDesiredVersion == nil)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == Self.target)
        }
    }

    @Test("cancelling withdraws the assignment, offline agent and all")
    func cancelClearsTheAssignment() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            // Offline on purpose: this is the state a stuck update leaves the
            // agent in, and the one in which re-issuing the update is refused.
            let agent = try await self.makeAgent(
                app: app, org: org, name: "aa-agent", autoUpdate: false, online: false)
            agent.assignUpdate(
                version: "1.9.0-rc1", source: .manual, artifact: Self.stubArtifact,
                at: .testing(Date()))
            agent.recordUpdateFailure("did not re-register at 1.9.0-rc1")
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)/actions/update") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(AgentResponse.self)
                #expect(body.updateDesiredVersion == nil)
                #expect(body.updateAssignmentSource == nil)
                #expect(body.updateFailureReason == nil)
            }

            let row = try await self.reload(agent, on: app)
            #expect(row.updateDesiredVersion == nil)
            #expect(row.updateArtifactOverride == nil)
            #expect(row.updateAttemptedAt == nil)

            // Idempotent: cancelling again is a no-op success.
            try await app.test(.DELETE, "/api/agents/\(agent.id!)/actions/update") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("withdrawing auto-update leaves an operator's own update assignment alone")
    func withdrawalKeepsManualAssignment() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.assignUpdate(
                version: "1.9.0-rc1", source: .manual, at: .testing(Date()))
            try await agent.save(on: app.db)

            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": false])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(AgentResponse.self)
                #expect(!body.autoUpdate)
                // Withdrawing from the fleet rollout is not a cancellation of
                // an update the operator asked for directly — that path needs
                // no enrollment in the first place.
                #expect(body.updateDesiredVersion == "1.9.0-rc1")
                #expect(body.updateAssignmentSource == "manual")
            }
        }
    }

    @Test("an unresolvable artifact defers assignment instead of burning the agent's budget")
    func unresolvableArtifactDefersAssignment() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in
                throw Abort(.badGateway, reason: "release host down")
            }
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")

            await self.sweep(app)

            let row = try await self.reload(agent, on: app)
            #expect(row.updateDesiredVersion == nil)
            #expect(row.updateFailureReason == nil)
        }
    }

    // MARK: - Sync assembly

    @Test("the sync carries the assigned update with the freshly resolved artifact")
    func syncCarriesAssignedUpdate() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.updateDesiredVersion = Self.target
            agent.updateAttemptedAt = Date()
            try await agent.save(on: app.db)

            let sync = try await app.desiredStateAssembler.assemble(
                agentId: agent.requireID().uuidString)

            try #require(sync.hasDesiredAgentUpdate)
            let update = sync.desiredAgentUpdate
            #expect(update.targetVersion == Self.target)
            #expect(update.artifactURL == Self.stubArtifact.url)
            #expect(update.sha256 == Self.validDigest)
            #expect(update.artifactKind == .tarball)
            #expect(update.tarballMember == "strato-agent")
        }
    }

    @Test("the sync omits the update for unassigned and converged agents")
    func syncOmitsUpdateWhenNotActionable() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let unassigned = try await self.makeAgent(app: app, org: org, name: "aa-unassigned")

            let converged = try await self.makeAgent(app: app, org: org, name: "bb-converged", version: "v1.4.0")
            converged.updateDesiredVersion = Self.target
            try await converged.save(on: app.db)

            for agent in [unassigned, converged] {
                let sync = try await app.desiredStateAssembler.assemble(
                    agentId: agent.requireID().uuidString)
                #expect(!sync.hasDesiredAgentUpdate, "\(agent.name) must not be sent an update")
            }
        }
    }

    @Test("an artifact-resolution outage omits the update but not the sync")
    func assemblySurvivesResolutionOutage() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in
                throw Abort(.badGateway, reason: "release host down")
            }
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.updateDesiredVersion = Self.target
            try await agent.save(on: app.db)

            let sync = try await app.desiredStateAssembler.assemble(
                agentId: agent.requireID().uuidString)
            #expect(!sync.hasDesiredAgentUpdate)
        }
    }

    @Test("post-update regression halts only automatic assignments", arguments: [false, true])
    func postUpdateRegression(manual: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            try await self.pinHeartbeat(second, at: now, on: app)
            first.tpmCapable = true
            first.assignUpdate(version: Self.target, source: manual ? .manual : .rollout, at: .testing(now))
            try await first.save(on: app.db)
            let row = try await self.reload(first, on: app)
            #expect(row.updateHealthBaseline?.capabilities.contains("tpm") == true)
            row.version = Self.target
            row.tpmCapable = false
            self.targetHealth(row, at: now.addingTimeInterval(1), register: true)
            try await row.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            let failed = try await self.reload(first, on: app)
            #expect(failed.updateFailureReason?.contains("tpm") == true)
            #expect(failed.updateDesiredVersion == Self.target)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == (manual ? Self.target : nil))
            // Target equality and recovery cannot erase a terminal failure.
            failed.tpmCapable = true
            try await failed.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(2)))
            #expect(try await self.reload(first, on: app).updateFailureReason == failed.updateFailureReason)
        }
    }

    @Test(
        "degraded dependency health fails even when placement still allows it",
        arguments: [NodeDependencyFunctionalState.degraded, .unhealthy])
    func dependencyRegression(state: NodeDependencyFunctionalState) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            try await self.pinHeartbeat(second, at: now, on: app)
            func sample(_ state: NodeDependencyFunctionalState) -> NodeDependencyObservation {
                NodeDependencyObservation(
                    id: .libvirt, role: .compute, desiredState: .required,
                    ownership: .observeOnly, supervisorState: .active, compatibility: .compatible,
                    functionalState: state, checkedAt: now, affectedCapabilities: [.qemuPlacement])
            }
            first.dependencyObservations = [sample(.healthy)]
            first.dependencyObservationsReceivedAt = now
            first.hypervisors = [HypervisorSupport(type: .qemu, available: true, accelerated: true)]
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            first.dependencyObservations = [sample(state)]
            self.targetHealth(first, at: now.addingTimeInterval(1), register: true)
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            #expect(try await self.reload(first, on: app).updateFailureReason?.contains("libvirt") == true)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
        }
    }

    @Test(
        "backend subcapabilities are retained",
        arguments: ["backend", "accelerated", "snapshots", "vsock", "guest_exec", "volume_io_limits"])
    func backendRegression(lost: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            first.hypervisors = [
                HypervisorSupport(
                    type: .firecracker, available: true, accelerated: true,
                    supportsSnapshots: true, supportsVsock: true, supportsGuestExec: true, supportsVolumeIOLimits: true)
            ]
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            first.hypervisors = [
                HypervisorSupport(
                    type: .firecracker, available: lost != "backend",
                    accelerated: lost != "accelerated", supportsSnapshots: lost != "snapshots",
                    supportsVsock: lost != "vsock", supportsGuestExec: lost != "guest_exec",
                    supportsVolumeIOLimits: lost != "volume_io_limits")
            ]
            self.targetHealth(first, at: now.addingTimeInterval(1), register: true)
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            #expect(
                try await self.reload(first, on: app).updateFailureReason?.contains("hypervisor:firecracker") == true)
        }
    }

    @Test("registration without inventory cannot converge and eventually exhausts its budget")
    func missingTargetEvidence() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            first.updateTargetRegisteredAt = now.addingTimeInterval(1)
            first.dependencyObservationsReceivedAt = now.addingTimeInterval(1)
            first.lastHeartbeat = now.addingTimeInterval(1)
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(60)))
            #expect(try await self.reload(first, on: app).updateVerificationStartedAt == nil)
            await self.sweep(app, at: .testing(now.addingTimeInterval(601)))
            #expect(try await self.reload(first, on: app).updateFailureReason?.contains("verification") == true)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
        }
    }

    @Test("a restarted assignment clock cannot reuse an earlier health interval")
    func retryRestartsVerification() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            first.updateVerificationStartedAt = now.addingTimeInterval(1)
            first.updateTargetRegisteredAt = now.addingTimeInterval(1)
            first.updateAttemptedAt = now.addingTimeInterval(70)  // Restart a retained assignment's clock.
            self.targetHealth(first, at: now.addingTimeInterval(70))
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(70)))
            let row = try await self.reload(first, on: app)
            #expect(row.updateDesiredVersion == Self.target)
            #expect(row.updateVerificationStartedAt == now.addingTimeInterval(70))
        }
    }

    @Test("parked assignments still require fresh target health")
    func parkedVerification() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(Date()))
            agent.updateAttemptedAt = nil
            agent.version = Self.target
            try await self.verifyTarget(agent, on: app)
            #expect(try await self.reload(agent, on: app).updateDesiredVersion == nil)
        }
    }

    @Test("target registration starts evidence again without erasing failure")
    func registrationVerification() throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let agent = unsavedAgent()
        agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
        agent.recordUpdateFailure("terminal failure")
        agent.updateVerificationStartedAt = now
        agent.updateInventoryReceivedAt = now
        let registration = AgentRegisterMessage(
            agentId: try agent.requireID().uuidString, hostname: agent.hostname, version: Self.target,
            resources: agent.resources, architecture: .x86_64, hypervisors: [])
        agent.apply(registration: registration, dependencyObservations: [], receivedAt: now.addingTimeInterval(1))
        #expect(agent.updateTargetRegisteredAt == now.addingTimeInterval(1))
        #expect(agent.updateVerificationStartedAt == nil)
        #expect(agent.updateInventoryReceivedAt == nil)
        #expect(agent.updateFailureReason == "terminal failure")
    }

    @Test("incomplete and unroutable inventory fail target verification", arguments: [false, true])
    func inventoryRegression(complete: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            try await self.pinHeartbeat(second, at: now, on: app)
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            self.targetHealth(first, at: now.addingTimeInterval(1), register: true)
            first.manifestInventoryComplete = complete
            first.manifestStatusReason = "unroutable workload"
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            #expect(try await self.reload(first, on: app).updateFailureReason?.contains("inventory") == true)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
        }
    }

    private func clusterProbe(
        _ desired: NodeDependencyDesiredState, at date: Date, health: NodeDependencyFunctionalState = .healthy
    ) -> NodeDependencyObservation {
        NodeDependencyObservation(
            id: .cephCluster, role: .storage, desiredState: desired, ownership: .observeOnly,
            supervisorState: .notApplicable, compatibility: .compatible, functionalState: health,
            checkedAt: date, affectedCapabilities: [.cephClusterHost])
    }

    @Test(
        "A manual update waits for the managed Ceph role and distinct current-session probes",
        arguments: [false, true])
    func managedClusterStartup(sequenced: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let host = try await self.makeAgent(app: app, org: org, name: "ceph-host", autoUpdate: false)
            let id = try host.requireID().uuidString
            let key = host.identity.key
            let before = Date().addingTimeInterval(-1)
            host.dependencyObservations = [self.clusterProbe(.required, at: before)]
            host.dependencyObservationsReceivedAt = before
            try await host.save(on: app.db)
            try await app.test(.POST, "/api/agents/\(id)/actions/update") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "artifactUrl": Self.stubArtifact.url, "sha256": Self.validDigest, "targetVersion": Self.target,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            let row = try await self.reload(host, on: app)
            #expect(row.updateHealthBaseline?.capabilities.contains("dependency:ceph_cluster_host") == true)
            let now = try await ClusterClock.read(on: app.db).date
            let old = UUID()
            try await app.agentService.beginObservedInventorySession(for: key, sessionID: old)
            let session = UUID()
            try await app.agentService.beginObservedInventorySession(for: key, sessionID: session)
            try self.register(row, version: Self.target, at: now)
            var disabled = self.clusterProbe(.disabled, at: now)
            if sequenced { disabled.probeSequence = 1 }
            row.dependencyObservations = [disabled]
            self.targetHealth(row, at: now)
            try await row.save(on: app.db)
            let start = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.up) + 20)
            var healthy = self.clusterProbe(.required, at: start)
            if sequenced { healthy.probeSequence = 2 }
            try await app.agentService.updateAgentHeartbeat(
                AgentHeartbeatMessage(agentId: id, resources: row.resources, dependencyObservations: [healthy]),
                fromAgentKey: key, inventorySession: old)
            await self.sweep(app, at: .testing(now.addingTimeInterval(10)))
            #expect(try await self.reload(host, on: app).updateVerificationStartedAt == nil)
            #expect(try await self.review(of: host, on: app)?.verdict == .pending)
            try await app.test(.GET, "/api/agents/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let status = try res.content.decode(AgentResponse.self)
                #expect(status.updateDesiredVersion == Self.target)
                #expect(status.updateBlockedReason?.contains("Ceph") == true)
                #expect(status.updateFailureReason == nil)
            }

            func report(_ probe: NodeDependencyObservation, after seconds: TimeInterval) async throws -> Agent {
                let heartbeat = AgentHeartbeatMessage(
                    agentId: id, resources: row.resources, dependencyObservations: [probe])
                let envelope = try MessageEnvelope(message: heartbeat)
                try await app.agentService.updateAgentHeartbeat(
                    envelope.decode(as: AgentHeartbeatMessage.self), fromAgentKey: key, inventorySession: session)
                let current = try await self.reload(host, on: app)
                #expect(current.dependencyObservations.first?.optionalProbeSequence == probe.optionalProbeSequence)
                let received = start.addingTimeInterval(seconds)
                self.targetHealth(current, at: received)
                try await current.save(on: app.db)
                await self.sweep(app, at: .testing(received))
                return try await self.reload(host, on: app)
            }
            #expect(try await report(healthy, after: 0).updateVerificationStartedAt == start)
            #expect(try await report(disabled, after: 30).updateFailureReason == nil)
            #expect(try await report(healthy, after: 60).updateDesiredVersion == Self.target)
            if sequenced {
                // Neither a missing sequence nor an old one with a newer
                // wall clock can finish the interval.
                var replay = self.clusterProbe(.required, at: start.addingTimeInterval(3600))
                #expect(try await report(replay, after: 60).updateDesiredVersion == Self.target)
                replay.probeSequence = 1
                #expect(try await report(replay, after: 60).updateDesiredVersion == Self.target)
            }
            var later = self.clusterProbe(.required, at: start.addingTimeInterval(sequenced ? -3600 : 61))
            if sequenced { later.probeSequence = 3 }
            #expect(try await report(later, after: 61).updateDesiredVersion == nil)
            #expect(try await self.review(of: host, on: app)?.verdict == .keep)
        }
    }

    @Test(
        "Ceph startup neither hides regressions nor extends the health budget",
        arguments: ["missing", "disabled", "unhealthy", "lostRole", "tpm"])
    func managedClusterFailure(signal: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let host = try await self.makeAgent(app: app, org: org, name: "ceph-host")
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            host.dependencyObservations = [self.clusterProbe(.required, at: now)]
            host.dependencyObservationsReceivedAt = now
            host.tpmCapable = signal == "tpm"
            host.assignUpdate(version: Self.target, source: .manual, at: .testing(now))
            host.version = Self.target
            host.tpmCapable = false
            let startup = signal == "missing" || signal == "disabled"
            let offset = startup ? AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 1 : 20
            let received = now.addingTimeInterval(offset)
            self.targetHealth(host, at: received)
            host.updateTargetRegisteredAt = now
            if signal == "lostRole" { host.updateVerificationStartedAt = now }
            switch signal {
            case "missing": host.dependencyObservations = []
            case "unhealthy":
                host.dependencyObservations = [self.clusterProbe(.required, at: received, health: .unhealthy)]
            default: host.dependencyObservations = [self.clusterProbe(.disabled, at: received)]
            }
            try await host.save(on: app.db)
            await self.sweep(app, at: .testing(received))
            let failed = try await self.reload(host, on: app)
            let reason = try #require(failed.updateFailureReason)
            #expect(reason.contains(startup ? "verification" : (signal == "tpm" ? "tpm" : "ceph_cluster")))
            #expect(failed.updateReview.verdict == .goBack)
        }
    }

    @Test("fresh later evidence and the full interval are required; capability gain passes")
    func verificationInterval() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            first.tpmCapable = true  // Newly gained capability is allowed.
            first.updateTargetRegisteredAt = now.addingTimeInterval(1)
            first.dependencyObservationsReceivedAt = now  // Pre-update evidence cannot pass.
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            #expect(try await self.reload(first, on: app).updateVerificationStartedAt == nil)
            let start = now.addingTimeInterval(2)
            self.targetHealth(first, at: start)
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(start))
            var row = try await self.reload(first, on: app)
            #expect(row.updateVerificationStartedAt == start)
            let before = start.addingTimeInterval(59)
            self.targetHealth(row, at: before)
            try await row.save(on: app.db)
            await self.sweep(app, at: .testing(before))
            row = try await self.reload(first, on: app)
            #expect(row.updateDesiredVersion == Self.target)
            // Passage of time alone cannot replace a sample at the far boundary.
            await self.sweep(app, at: .testing(start.addingTimeInterval(60)))
            #expect(try await self.reload(first, on: app).updateDesiredVersion == Self.target)
            self.targetHealth(row, at: start.addingTimeInterval(60))
            try await row.save(on: app.db)
            await self.sweep(app, at: .testing(start.addingTimeInterval(60)))
            row = try await self.reload(first, on: app)
            #expect(row.updateDesiredVersion == nil)
            #expect(row.updateHealthBaseline == nil)
            #expect(row.updateTargetRegisteredAt == nil)
            #expect(row.updateVerificationStartedAt == nil)
        }
    }

    @Test(
        "A late sweep requires both receipts within the completed verification window",
        arguments: [
            (inventory: -1.0, dependencies: -1.0, passes: true),
            (0, 0, true), (-1, 0, true), (0, -1, true),
            (-1, 1, false), (1, -1, false), (1, 1, false),
            (-2, 0, false), (0, -2, false),
        ])
    func lateSweep(inventory: TimeInterval, dependencies: TimeInterval, passes: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let host = try await self.makeAgent(app: app, org: org, name: "late-agent")
            host.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            host.version = Self.target
            let deadline = now.addingTimeInterval(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds)
            host.updateTargetRegisteredAt = now
            host.updateVerificationStartedAt = deadline.addingTimeInterval(
                -AgentMaintenanceLoop.autoUpdateVerificationSeconds - 1)
            // Verification finishes one second before the deadline. A newer
            // heartbeat alone cannot make an early inventory count, or vice versa.
            host.lastHeartbeat = deadline.addingTimeInterval(10)
            host.updateInventoryReceivedAt = deadline.addingTimeInterval(inventory)
            host.dependencyObservationsReceivedAt = deadline.addingTimeInterval(dependencies)
            try await host.save(on: app.db)
            await self.sweep(app, at: .testing(deadline.addingTimeInterval(20)))
            let row = try await self.reload(host, on: app)
            #expect((row.updateFailureReason == nil) == passes)
            #expect((row.updateDesiredVersion == nil) == passes)
        }
    }

    @Test(
        "disappearance and stale inventory or dependencies fail an active window",
        arguments: ["heartbeat", "inventory", "dependencies"])
    func staleVerification(signal: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            first.version = Self.target
            let start = now.addingTimeInterval(1)
            self.targetHealth(first, at: start, register: true)
            try await first.save(on: app.db)
            await self.sweep(app, at: .testing(start))
            let row = try await self.reload(first, on: app)
            let end = start.addingTimeInterval(60)
            self.targetHealth(row, at: end)
            switch signal {
            case "heartbeat": row.lastHeartbeat = start
            case "inventory": row.updateInventoryReceivedAt = start
            default: row.dependencyObservationsReceivedAt = start
            }
            try await row.save(on: app.db)
            await self.sweep(app, at: .testing(end))
            #expect(try await self.reload(first, on: app).updateFailureReason?.contains("stale") == true)
            #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
        }
    }

    /// Inject the change while the sweep evaluates an earlier assignment,
    /// after loading the fleet and before locking the agent under test.
    private func addEarlierAssignment(app: Application, org: Organization, at now: Date) async throws {
        let earlier = try await makeAgent(app: app, org: org, name: "00-first", autoUpdate: false)
        earlier.assignUpdate(version: Self.target, source: .manual, at: .testing(now))
        earlier.recordUpdateFailure("manual failure leaves rollout free to advance")
        try await earlier.save(on: app.db)
    }

    @Test(
        "Convergence rechecks reports and assignments committed after its snapshot",
        arguments: ["failure", "inventory", "assignment", "healthy"])
    func convergenceRechecksCurrentAgent(change: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")
            try await self.pinHeartbeat(second, at: now, on: app)
            first.assignUpdate(version: Self.target, source: .rollout, at: .testing(now.addingTimeInterval(-120)))
            first.version = Self.target
            first.updateTargetRegisteredAt = now.addingTimeInterval(-119)
            first.updateVerificationStartedAt = now.addingTimeInterval(-60)
            self.targetHealth(first, at: now)
            try await first.save(on: app.db)
            let id = try first.requireID()
            try await self.addEarlierAssignment(app: app, org: org, at: now)
            let injected = Mutex(false)
            app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
            await app.agentMaintenance.sweepAgentAutoUpdates(
                at: .testing(now),
                currentInstant: { db in
                    let shouldInject = injected.withLock { value in
                        guard !value else { return false }
                        value = true
                        return true
                    }
                    guard shouldInject else { return .testing(now.addingTimeInterval(1)) }
                    let current = try #require(try await Agent.find(id, on: db))
                    switch change {
                    case "healthy":
                        let received = now.addingTimeInterval(1)
                        current.lastHeartbeat = received
                        current.updateInventoryReceivedAt = received
                        current.dependencyObservationsReceivedAt = received
                    case "failure": current.recordUpdateFailure("late terminal failure")
                    case "inventory": current.manifestStatusReason = "late inventory degradation"
                    default: current.assignUpdate(version: "different-target", source: .manual, at: .testing(now))
                    }
                    try await current.save(on: db)
                    return .testing(now)
                })
            let retained = try await self.reload(first, on: app)
            if change == "healthy" {
                #expect(retained.updateFailureReason == nil)
                #expect(retained.updateDesiredVersion == nil)
                #expect(try await self.reload(second, on: app).updateDesiredVersion == Self.target)
                return
            }
            #expect(retained.updateDesiredVersion == (change == "assignment" ? "different-target" : Self.target))
            if change == "failure" { #expect(retained.updateFailureReason == "late terminal failure") }
            if change == "inventory" { #expect(retained.manifestStatusReason == "late inventory degradation") }
            #expect(try await self.reload(second, on: app).updateDesiredVersion == nil)
        }
    }

    @Test(
        "A stale sweep cannot cancel or fail an operator's new assignment", arguments: ["reset", "timeout", "cancel"])
    func updateBookkeepingRace(change: String) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "racing-agent")
            let id = try agent.requireID()
            let now = Date()
            agent.assignUpdate(
                version: change == "reset" ? "0.9.0" : Self.target, source: .rollout,
                at: .testing(now.addingTimeInterval(-3600)))
            try await agent.save(on: app.db)
            try await self.addEarlierAssignment(app: app, org: org, at: now)
            let injected = Mutex(false)
            app.coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: app.logger)
            await app.agentMaintenance.sweepAgentAutoUpdates(
                at: .testing(now),
                currentInstant: { db in
                    let first = injected.withLock { value in
                        defer { value = true }
                        return !value
                    }
                    guard first else { return .testing(now) }
                    let current = try #require(try await Agent.find(id, on: db))
                    if change == "cancel" {
                        current.clearUpdateAssignment()
                    } else {
                        current.assignUpdate(version: Self.target, source: .manual, at: .testing(now))
                    }
                    try await current.save(on: db)
                    return .testing(now)
                })
            let retained = try await self.reload(agent, on: app)
            #expect(retained.updateDesiredVersion == (change == "cancel" ? nil : Self.target))
            #expect(retained.updateAssignmentSource == (change == "cancel" ? nil : .manual))
            #expect(retained.updateFailureReason == nil)
        }
    }

    // MARK: - Observed update status

    private func report(
        from agent: Agent, status: ObservedAgentUpdateStatus?
    ) throws -> MessageEnvelope {
        try MessageEnvelope(
            message: ObservedStateReport(
                agentId: try agent.requireID().uuidString,
                vms: [],
                resources: AgentResources(
                    totalCPU: 8, availableCPU: 8,
                    totalMemory: 16_000_000_000, availableMemory: 16_000_000_000,
                    totalDisk: 100_000_000_000, availableDisk: 100_000_000_000
                ),
                agentUpdateStatus: status
            ))
    }

    @Test("a blocked report lands on the row and a clean report clears it")
    func blockedReportRoundTrip() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.updateDesiredVersion = Self.target
            agent.updateAttemptedAt = Date()
            try await agent.save(on: app.db)

            let blocked = ObservedAgentUpdateStatus(
                targetVersion: Self.target,
                disposition: ObservedAgentUpdateStatus.dispositionBlocked,
                reason: "1 reconcile work item(s) are in flight"
            )
            await app.agentService.applyObservedStateReport(
                try self.report(from: agent, status: blocked), fromAgentKey: agent.identity.key)
            var row = try await self.reload(agent, on: app)
            #expect(row.updateBlockedReason == "1 reconcile work item(s) are in flight")
            #expect(row.updateFailureReason == nil)

            await app.agentService.applyObservedStateReport(
                try self.report(from: agent, status: nil), fromAgentKey: agent.identity.key)
            row = try await self.reload(agent, on: app)
            #expect(row.updateBlockedReason == nil)
            #expect(row.updateInventoryReceivedAt != nil)
        }
    }

    @Test("a failed report records the terminal failure that halts the rollout")
    func failedReportHalts() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let first = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            first.updateDesiredVersion = Self.target
            first.updateAttemptedAt = Date()
            try await first.save(on: app.db)
            let second = try await self.makeAgent(app: app, org: org, name: "bb-agent")

            let failed = ObservedAgentUpdateStatus(
                targetVersion: Self.target,
                disposition: ObservedAgentUpdateStatus.dispositionFailed,
                reason: "artifact checksum mismatch"
            )
            await app.agentService.applyObservedStateReport(
                try self.report(from: first, status: failed), fromAgentKey: first.identity.key)

            let firstRow = try await self.reload(first, on: app)
            #expect(firstRow.updateFailureReason == "artifact checksum mismatch")

            await self.sweep(app)
            let secondRow = try await self.reload(second, on: app)
            #expect(secondRow.updateDesiredVersion == nil)
        }
    }

    @Test("a report about a superseded target is ignored")
    func staleReportIgnored() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.updateDesiredVersion = Self.target
            agent.updateAttemptedAt = Date()
            try await agent.save(on: app.db)

            let stale = ObservedAgentUpdateStatus(
                targetVersion: "1.3.0",
                disposition: ObservedAgentUpdateStatus.dispositionFailed,
                reason: "old news"
            )
            await app.agentService.applyObservedStateReport(
                try self.report(from: agent, status: stale), fromAgentKey: agent.identity.key)

            let row = try await self.reload(agent, on: app)
            #expect(row.updateFailureReason == nil)
            #expect(row.updateBlockedReason == nil)
        }
    }

    // MARK: - PATCH toggle

    @Test("PATCH enrolls an agent and withdrawal clears the rollout state")
    func patchTogglesEnrollment() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent", autoUpdate: false)

            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": true])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(AgentResponse.self)
                #expect(body.autoUpdate)
            }

            // Simulate an in-flight assignment, then withdraw.
            let row = try await self.reload(agent, on: app)
            row.updateDesiredVersion = Self.target
            row.updateAttemptedAt = Date()
            row.updateBlockedReason = "blocked"
            row.updateFailureReason = "failed"
            try await row.save(on: app.db)

            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": false])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(AgentResponse.self)
                #expect(!body.autoUpdate)
                #expect(body.updateDesiredVersion == nil)
                #expect(body.updateBlockedReason == nil)
                #expect(body.updateFailureReason == nil)
            }

            let after = try await self.reload(agent, on: app)
            #expect(!after.autoUpdate)
            #expect(after.updateDesiredVersion == nil)
            #expect(after.updateAttemptedAt == nil)
        }
    }

    @Test("re-enrolling clears a previous failure so the rollout can retry")
    func reenrollClearsFailure() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent", autoUpdate: false)
            agent.updateFailureReason = "did not re-register"
            try await agent.save(on: app.db)

            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": true])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let after = try await self.reload(agent, on: app)
            #expect(after.autoUpdate)
            #expect(after.updateFailureReason == nil)
        }
    }

    @Test("re-enrolling with an assignment in place restarts the health budget")
    func reenrollRestartsTheBudgetClock() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            // Clearing the failure alone is a retry that never had a chance:
            // the original `updateAttemptedAt` is already past the budget, so
            // the next sweep tick re-records the same failure immediately.
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent", autoUpdate: false)
            let staleClock = Date(timeIntervalSinceNow: -(AgentMaintenanceLoop.autoUpdateHealthBudgetSeconds + 60))
            agent.assignUpdate(
                version: Self.target, source: .rollout, at: .testing(staleClock))
            agent.recordUpdateFailure("did not re-register at \(Self.target)")
            try await agent.save(on: app.db)

            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": true])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let after = try await self.reload(agent, on: app)
            #expect(after.updateFailureReason == nil)
            #expect((after.updateAttemptedAt ?? staleClock) > staleClock)

            // And the retry survives a sweep instead of re-failing on the spot.
            await self.sweep(app)
            #expect(try await self.reload(agent, on: app).updateFailureReason == nil)
        }
    }

    @Test("an agent-reported failure drops the pinned artifact")
    func reportedFailureDropsTheArtifact() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.assignUpdate(
                version: Self.target, source: .manual, artifact: Self.stubArtifact,
                at: .testing(Date()))
            try await agent.save(on: app.db)

            let failed = ObservedAgentUpdateStatus(
                targetVersion: Self.target,
                disposition: ObservedAgentUpdateStatus.dispositionFailed,
                reason: "artifact checksum mismatch"
            )
            await app.agentService.applyObservedStateReport(
                try self.report(from: agent, status: failed), fromAgentKey: agent.identity.key)

            let row = try await self.reload(agent, on: app)
            #expect(row.updateFailureReason == "artifact checksum mismatch")
            #expect(row.updateArtifactOverride == nil)
            // The assignment itself stays: it is what the operator sees, and
            // what a returning agent could still converge on.
            #expect(row.updateDesiredVersion == Self.target)
        }
    }

    @Test("a failure from before a retry isn't taken for the result of the retry")
    func staleFailureAfterRetry() async throws {
        try await withAutoUpdateApp { app, _, org, token in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent", autoUpdate: false)
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(Date(timeIntervalSinceNow: -120)))
            try await agent.save(on: app.db)
            func assignment() async throws -> Int64 {
                let row = try await self.reload(agent, on: app)
                let update = await app.desiredStateAssembler.desiredAgentUpdateForSync(agent: row)
                return try #require(update?.optionalAssignedAtMs)
            }
            func reportFailure(_ reason: String, of assignedAt: Int64?) async throws -> String? {
                let failed = ObservedAgentUpdateStatus(
                    targetVersion: Self.target, disposition: ObservedAgentUpdateStatus.dispositionFailed,
                    reason: reason, assignedAtMs: assignedAt)
                await app.agentService.applyObservedStateReport(
                    try self.report(from: agent, status: failed), fromAgentKey: agent.identity.key)
                return try await self.reload(agent, on: app).updateFailureReason
            }

            let first = try await assignment()
            #expect(try await reportFailure("Open vSwitch is too old", of: first) == "Open vSwitch is too old")

            // Turning auto-update on again is one of the ways to retry.
            try await app.test(.PATCH, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["autoUpdate": true])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let second = try await assignment()
            #expect(second > first)
            #expect(try await reportFailure("Open vSwitch is too old", of: first) == nil)
            #expect(try await reportFailure("still too old", of: second) == "still too old")

            // An agent from before the field says nothing about the attempt.
            #expect(try await reportFailure("checksum mismatch", of: nil) == "checksum mismatch")
        }
    }

    @Test("a parked assignment isn't a new one for the agent")
    func parkedAssignmentKeepsItsTime() {
        let agent = unsavedAgent()
        #expect(agent.updateAssignedAtMs == nil)
        let now = Date()
        agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
        #expect(agent.updateAssignedAtMs == Int64(now.timeIntervalSince1970 * 1000))
        agent.updateAttemptedAt = nil
        #expect(agent.updateAssignedAtMs == Int64(now.timeIntervalSince1970 * 1000))
        agent.clearUpdateAssignment()
        #expect(agent.updateAssignedAtMs == nil)
    }

    // MARK: - What the new agent is told about itself

    private func register(_ agent: Agent, version: String, at date: Date) throws {
        let registration = AgentRegisterMessage(
            agentId: try agent.requireID().uuidString, hostname: agent.hostname, version: version,
            resources: agent.resources, architecture: .x86_64, hypervisors: [])
        agent.apply(registration: registration, dependencyObservations: [], receivedAt: date)
    }

    private func review(of agent: Agent, on app: Application) async throws -> AgentUpdateReview? {
        try await app.desiredStateAssembler.assemble(agentId: agent.requireID().uuidString)
            .optionalAgentUpdateReview
    }

    @Test("An updated agent is told to wait, and to stay once its checks pass")
    func reviewOfWorkingVersion() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            #expect(try await self.review(of: agent, on: app)?.verdict == .keep)
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            try await agent.save(on: app.db)
            // Nobody minds the version that is about to be replaced.
            #expect(try await self.review(of: agent, on: app)?.verdict == .keep)
            agent.version = Self.target
            try await agent.save(on: app.db)
            #expect(try await self.review(of: agent, on: app)?.verdict == .pending)
            agent.clearUpdateAssignment()
            try await agent.save(on: app.db)
            #expect(try await self.review(of: agent, on: app)?.verdict == .keep)
        }
    }

    @Test("A new version that lost a capability is told to go back, and why")
    func reviewOfRegression() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.tpmCapable = true
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            agent.version = Self.target
            agent.tpmCapable = false
            self.targetHealth(agent, at: now.addingTimeInterval(1), register: true)
            try await agent.save(on: app.db)
            await self.sweep(app, at: .testing(now.addingTimeInterval(1)))
            let review = try await self.review(of: agent, on: app)
            #expect(review?.verdict == .goBack)
            #expect(review?.reason == "target-version lost required working capabilities: tpm")
        }
    }

    @Test("A host whose state before the update isn't known is an operator's to look at and cancel")
    func reviewWithoutBaseline() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent", version: Self.target)
            agent.updateDesiredVersion = Self.target
            try await agent.save(on: app.db)
            await self.sweep(app)
            #expect(try await self.reload(agent, on: app).updateFailureReason?.contains("explicitly cancel") == true)
            #expect(try await self.review(of: agent, on: app)?.verdict == .keep)
        }
    }

    @Test("Missing reports count against the new version only while its heartbeats arrive", arguments: [true, false])
    func missingReports(heartbeats: Bool) async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            agent.version = Self.target
            self.targetHealth(agent, at: now.addingTimeInterval(1), register: true)
            agent.updateVerificationStartedAt = now.addingTimeInterval(1)
            let end = now.addingTimeInterval(61)
            // Without them it still counts as online: the last one is 40 seconds old.
            agent.lastHeartbeat = heartbeats ? end : end.addingTimeInterval(-40)
            try await agent.save(on: app.db)
            await self.sweep(app, at: .testing(end))
            #expect(try await self.reload(agent, on: app).updateFailureReason?.contains("stale") == true)
            #expect(try await self.review(of: agent, on: app)?.verdict == (heartbeats ? .goBack : .keep))
        }
    }

    @Test("A control plane that was away takes back its verdict when the new version is there")
    func outageDuringUpdate() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            try await self.pinHeartbeat(agent, at: now, on: app)
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
            try await agent.save(on: app.db)
            let back = now.addingTimeInterval(1200)
            await self.sweep(app, at: .testing(back))
            var row = try await self.reload(agent, on: app)
            #expect(row.updateFailureReason?.contains("did not re-register") == true)

            try self.register(row, version: Self.target, at: back.addingTimeInterval(5))
            try await row.save(on: app.db)
            #expect(row.updateFailureReason == nil)
            #expect(try await self.review(of: agent, on: app)?.verdict == .pending)
            // Its checks get their full time.
            await self.sweep(app, at: .testing(back.addingTimeInterval(500)))
            row = try await self.reload(agent, on: app)
            #expect(row.updateFailureReason == nil)
            await self.sweep(app, at: .testing(back.addingTimeInterval(606)))
            #expect(try await self.reload(agent, on: app).updateFailureReason != nil)
        }
    }

    @Test("An agent that keeps reconnecting doesn't get more time for its checks")
    func reconnectingAgent() throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let agent = unsavedAgent()
        agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
        for second in stride(from: 10.0, through: 90, by: 20) {
            try register(agent, version: Self.target, at: now.addingTimeInterval(second))
            agent.lastHeartbeat = now.addingTimeInterval(second)
        }
        #expect(agent.updateAttemptedAt == now.addingTimeInterval(10))
        // After a real absence it does.
        try register(agent, version: Self.target, at: now.addingTimeInterval(400))
        #expect(agent.updateAttemptedAt == now.addingTimeInterval(400))
    }

    @Test("Coming back at the new version doesn't undo a failure of that version")
    func returnAfterRegression() throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let agent = unsavedAgent()
        agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(now))
        agent.recordUpdateFailure("lost tpm", cause: .unhealthy)
        try register(agent, version: Self.target, at: now.addingTimeInterval(400))
        #expect(agent.updateReview == AgentUpdateReview(verdict: .goBack, reason: "lost tpm"))
    }

    @Test("The reason that the previous agent gives replaces the control plane's guess")
    func reportAfterReturn() async throws {
        try await withAutoUpdateApp { app, _, org, _ in
            let agent = try await self.makeAgent(app: app, org: org, name: "aa-agent")
            agent.assignUpdate(version: Self.target, source: .rollout, at: .testing(Date()))
            agent.recordUpdateFailure("did not re-register", cause: .lostContact)
            try await agent.save(on: app.db)
            let reason = "went back to 1.0.0 because the new version didn't start within 3 minutes"
            await app.agentService.applyObservedStateReport(
                try self.report(
                    from: agent,
                    status: ObservedAgentUpdateStatus(
                        targetVersion: Self.target, disposition: ObservedAgentUpdateStatus.dispositionFailed,
                        reason: reason, assignedAtMs: agent.updateAssignedAtMs)), fromAgentKey: agent.identity.key)
            let row = try await self.reload(agent, on: app)
            #expect(row.updateFailureReason == reason)
            #expect(row.updateHealthBaseline?.failureCause == .other)
        }
    }
}
