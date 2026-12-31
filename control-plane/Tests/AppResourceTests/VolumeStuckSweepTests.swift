import Testing
import Vapor
import Fluent
import SQLKit
import VaporTesting
import StratoShared
import AppTestSupport
@testable import App

/// The volume backstop after STR-148.
///
/// This suite used to test a status-and-timestamp sweep that guessed which
/// transitional status had been abandoned and how long each one deserved,
/// because volumes carried no operation row to judge against. Both halves are
/// gone: a volume now stamps a `convergence_deadline` on every accepted
/// mutation, and `sweepStuckConvergence` — the same lock-free, exactly-once
/// pass VMs and sandboxes use — degrades it past that deadline.
@Suite("Volume Stuck Sweep Tests", .serialized, .postgresFixture)
final class VolumeStuckSweepTests {

    private func withVolumeTestApp(
        _ test: (Application, User, Project) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "voluser",
                email: "vol@example.com",
                displayName: "Volume User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Vol Org")
            let project = try await builder.createProject(
                name: "Vol Project",
                description: "Project for volume sweep tests",
                organization: org
            )

            try await test(app, user, project)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    /// Persists a volume with an outstanding mutation whose deadline is
    /// `overdueBy` seconds in the past.
    @discardableResult
    private func makeVolume(
        deadlineOverdueBy overdueBy: TimeInterval?,
        status: VolumeStatus = .creating,
        desired: DesiredVolumeStatus = .present,
        generation: Int64 = 1,
        observedGeneration: Int64 = 0,
        vmID: UUID? = nil,
        on app: Application,
        user: User,
        project: Project
    ) async throws -> Volume {
        let volume = Volume(
            name: "vol-\(UUID().uuidString.prefix(8))",
            description: "",
            projectID: project.id!, environment: "development",
            size: 10 * 1024 * 1024 * 1024,
            status: status,
            createdByID: user.id!
        )
        volume.desiredStatus = desired
        volume.generation = generation
        volume.observedGeneration = observedGeneration
        volume.$vm.id = vmID
        // An attached row names its device; the schema enforces that as a check
        // constraint (STR-129).
        volume.deviceName = vmID == nil ? nil : "disk0"
        if let overdueBy {
            volume.convergenceDeadline = Date().addingTimeInterval(-overdueBy)
        }
        try await volume.save(on: app.db)
        return volume
    }

    // MARK: - Degrading overdue volumes

    @Test("The sweep degrades only an unconverged volume past its convergence deadline")
    func sweepDegradesOnlyOverdueVolumes() async throws {
        try await withVolumeTestApp { app, user, project in
            let overdue = try await makeVolume(
                deadlineOverdueBy: 60, on: app, user: user, project: project)
            let inside = try await makeVolume(
                deadlineOverdueBy: -300, on: app, user: user, project: project)
            // Nil means "nothing outstanding". A resting volume that has never
            // had a mutation — or whose last one converged — is not the sweep's
            // business, and the SQL `NULL` comparison keeps it out of the query.
            let resting = try await makeVolume(
                deadlineOverdueBy: nil, status: .available, observedGeneration: 1,
                on: app, user: user, project: project)
            // The deadline is a backstop, not a verdict: a volume that converged
            // between the query and the claim is left alone, since the claim has
            // already dropped the deadline, which is all that was owed.
            let converged = try await makeVolume(
                deadlineOverdueBy: 60, status: .available, generation: 1, observedGeneration: 1,
                on: app, user: user, project: project)

            await app.agentMaintenance.sweepStuckConvergence()

            let swept = try #require(try await Volume.find(overdue.id, on: app.db))
            #expect(swept.conditions.degraded != nil)
            #expect(swept.errorMessage?.isEmpty == false)
            // Claimed: the deadline is cleared, so a second pass finds nothing.
            #expect(swept.convergenceDeadline == nil)

            let live = try #require(try await Volume.find(inside.id, on: app.db))
            #expect(live.conditions.degraded == nil)
            #expect(live.convergenceDeadline != nil)

            let untouched = try #require(try await Volume.find(resting.id, on: app.db))
            #expect(untouched.conditions.degraded == nil)
            #expect(untouched.status == .available)

            let settled = try #require(try await Volume.find(converged.id, on: app.db))
            #expect(settled.conditions.degraded == nil)
            #expect(settled.convergenceDeadline == nil)
        }
    }

    /// A terminating volume never reports converged — it is on its way out, not
    /// converging on anything — so a delete blocked on a finalizer falls
    /// through and degrades, which is what a stuck delete should look like.
    @Test("A stuck delete degrades rather than reading as converged")
    func stuckDeleteDegrades() async throws {
        try await withVolumeTestApp { app, user, project in
            let volume = try await makeVolume(
                deadlineOverdueBy: 60, status: .available, desired: .absent,
                generation: 2, observedGeneration: 2, on: app, user: user, project: project)
            volume.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await volume.save(on: app.db)

            await app.agentMaintenance.sweepStuckConvergence()

            let swept = try await #require(try await Volume.find(volume.id, on: app.db))
            #expect(swept.conditions.degraded != nil)
            #expect(!swept.conditions.converged)
            // The delete's intent survives: reverting it would resurrect a
            // volume the user deleted.
            #expect(swept.desiredStatus == .absent)
        }
    }

    /// A blocked volume report is already degraded for operator visibility.
    /// The deadline still finalizes its mutation, without replacing the remedy.
    @Test("A blocked volume deadline preserves the reported reason")
    func blockedVolumeDeadlinePreservesReason() async throws {
        try await withVolumeTestApp { app, user, project in
            let volume = try await makeVolume(
                deadlineOverdueBy: 60, status: .available, generation: 3, observedGeneration: 3,
                on: app, user: user, project: project)
            volume.errorMessage = "resize failed: no space left on device"
            volume.failedGeneration = 3
            try await volume.save(on: app.db)

            await app.agentMaintenance.sweepStuckConvergence()

            let swept = try await #require(try await Volume.find(volume.id, on: app.db))
            // The agent's reason survives — not overwritten with "Timed out…".
            #expect(swept.errorMessage == "resize failed: no space left on device")
            #expect(swept.conditions.degraded?.sinceGeneration == 3)
            #expect(swept.convergenceDeadline == nil)
        }
    }

    // MARK: - Orphaned terminating volumes

    /// The other backstop: a terminating volume whose finalizers all cleared
    /// but whose row survived — a crash between the last clear and the reap.
    @Test("A terminating volume is reaped once it holds no finalizer, and not before")
    func orphanedTerminatingVolumeIsReaped() async throws {
        try await withVolumeTestApp { app, user, project in
            let orphaned = try await makeVolume(
                deadlineOverdueBy: nil, status: .available, desired: .absent,
                generation: 2, observedGeneration: 2, on: app, user: user, project: project)
            let held = try await makeVolume(
                deadlineOverdueBy: nil, status: .available, desired: .absent,
                generation: 2, observedGeneration: 2, on: app, user: user, project: project)
            held.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await held.save(on: app.db)
            try await placeVolume(held, on: UUID().uuidString, using: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let past = Date().addingTimeInterval(-3600)
            try await sql.raw("UPDATE volumes SET updated_at = \(bind: past)").run()

            await app.agentMaintenance.sweepOrphanedTerminatingResources()

            #expect(try await Volume.find(orphaned.id, on: app.db) == nil)
            #expect(try await Volume.find(held.id, on: app.db) != nil)
        }
    }
}
