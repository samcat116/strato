import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing

@testable import App

@Suite("Steady-state divergence sweep", .serialized, .postgresFixture)
struct SteadyStateDivergenceTests {
    @Test("The sweep honors grace and exclusions, detects both kinds, and deduplicates episodes")
    func detectsSustainedDivergence() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Divergence Org")
            let project = try await builder.createProject(
                name: "Divergence Project", description: "sweep fixtures",
                organization: organization)

            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let cutoff = now.addingTimeInterval(-AgentMaintenanceLoop.steadyStateDivergenceGrace)

            func vm(
                _ name: String,
                desired: DesiredVMStatus = .running,
                status: VMStatus = .shutdown,
                generation: Int64 = 4,
                observedGeneration: Int64 = 4,
                changedAt: Date,
                deadline: Date? = nil
            ) async throws -> VM {
                let vm = try await builder.createVM(name: name, project: project)
                vm.desiredStatus = desired
                vm.setStatus(status, at: .testing(changedAt))
                vm.generation = generation
                vm.observedGeneration = observedGeneration
                vm.convergenceDeadline = deadline
                try await vm.save(on: app.db)
                return vm
            }

            let divergedVM = try await vm("diverged-vm", changedAt: cutoff)
            let recentVM = try await vm(
                "recent-vm", changedAt: cutoff.addingTimeInterval(1))
            _ = try await vm(
                "pending-vm", changedAt: cutoff,
                deadline: now.addingTimeInterval(60))
            _ = try await vm(
                "behind-vm", generation: 4, observedGeneration: 3, changedAt: cutoff)
            _ = try await vm("absent-vm", desired: .absent, changedAt: cutoff)
            _ = try await vm("satisfied-vm", status: .running, changedAt: cutoff)

            let divergedSandbox = try await builder.createSandbox(
                name: "diverged-sandbox", project: project)
            divergedSandbox.desiredStatus = .running
            divergedSandbox.setStatus(.stopped, at: .testing(cutoff))
            divergedSandbox.generation = 7
            divergedSandbox.observedGeneration = 7
            try await divergedSandbox.save(on: app.db)

            let instant = ClusterInstant.testing(now)
            let first = await app.agentMaintenance.sweepSteadyStateDivergence(at: instant)
            #expect(first == .init(vms: 1, sandboxes: 1, newlyDetected: 2))
            #expect(try #require(await VM.find(divergedVM.id, on: app.db)).divergenceDetectedAt == now)
            #expect(
                try #require(await Sandbox.find(divergedSandbox.id, on: app.db))
                    .divergenceDetectedAt == now)

            // The standing gauge counts remain, while the per-episode claims
            // prevent a second replica/pass from producing duplicate warnings.
            let second = await app.agentMaintenance.sweepSteadyStateDivergence(at: instant)
            #expect(second == .init(vms: 1, sandboxes: 1, newlyDetected: 0))

            // A recovered status starts a fresh episode and clears the claim.
            divergedVM.setStatus(.running, at: instant)
            try await divergedVM.save(on: app.db)
            divergedSandbox.setStatus(.running, at: instant)
            try await divergedSandbox.save(on: app.db)
            #expect(try #require(await VM.find(divergedVM.id, on: app.db)).divergenceDetectedAt == nil)
            #expect(
                try #require(await Sandbox.find(divergedSandbox.id, on: app.db))
                    .divergenceDetectedAt == nil)
            let recovered = await app.agentMaintenance.sweepSteadyStateDivergence(at: instant)
            #expect(recovered == .init(vms: 0, sandboxes: 0, newlyDetected: 0))

            // The exact 15-minute boundary is inclusive.
            recentVM.statusChangedAt = cutoff
            try await recentVM.save(on: app.db)
            let boundary = await app.agentMaintenance.sweepSteadyStateDivergence(at: instant)
            #expect(boundary == .init(vms: 1, sandboxes: 0, newlyDetected: 1))
        }
    }

    /// The sweep repeats in SQL what `isSatisfied(by:)` says in Swift. A state
    /// that only the Swift half learned about made every suspended sandbox count
    /// as diverged (STR-579).
    @Test("The sweep counts a sandbox exactly when its state doesn't satisfy what was asked for")
    func sandboxStatesMatchDesiredStatus() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Divergence States Org")
            let project = try await builder.createProject(
                name: "Divergence States", description: "sweep fixtures", organization: organization)
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let longAgo = now.addingTimeInterval(-2 * AgentMaintenanceLoop.steadyStateDivergenceGrace)

            var expected: Set<String> = []
            for desired in DesiredSandboxStatus.knownCases where desired != .absent {
                for status in SandboxStatus.knownCases {
                    let name = "\(desired.protocolValue)-\(status.protocolValue)"
                    let sandbox = try await builder.createSandbox(name: name, project: project)
                    sandbox.desiredStatus = desired
                    sandbox.setStatus(status, at: .testing(longAgo))
                    sandbox.generation = 3
                    sandbox.observedGeneration = 3
                    try await sandbox.save(on: app.db)
                    if !desired.isSatisfied(by: status) { expected.insert(name) }
                }
            }

            let counts = await app.agentMaintenance.sweepSteadyStateDivergence(at: .testing(now))
            let claimed = try await Sandbox.query(on: app.db)
                .filter(\.$divergenceDetectedAt != nil).all().map(\.name)
            #expect(Set(claimed) == expected)
            #expect(counts == .init(vms: 0, sandboxes: expected.count, newlyDetected: expected.count))
        }
    }
}
