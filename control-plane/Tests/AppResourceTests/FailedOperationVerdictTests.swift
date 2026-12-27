import Fluent
import Foundation
import NIOCore
import StratoShared
import Testing
import Vapor

@testable import App
import AppTestSupport

/// A failed mutation keeps its verdict and its reason once the resource has
/// settled at the generation that abandoned it, and the agent hears about that
/// generation at once (STR-460).
@Suite("Failed operation verdicts", .serialized, .postgresFixture)
final class FailedOperationVerdictTests {
    private struct Lab {
        let app: Application
        let builder: TestDataBuilder
        let fixture: ProjectFixture
        let agentID: String

        func vm(status: VMStatus = .shutdown, desired: DesiredVMStatus = .shutdown) async throws -> VM {
            let vm = try await builder.createVM(name: "failing-vm", project: fixture.project)
            vm.hypervisorId = agentID
            vm.setStatus(status)
            vm.desiredStatus = desired
            vm.generation = 1
            vm.observedGeneration = 1
            try await vm.save(on: app.db)
            return vm
        }

        func sandbox(
            status: SandboxStatus = .stopped, desired: DesiredSandboxStatus = .stopped
        ) async throws -> Sandbox {
            let sandbox = try await builder.createSandbox(name: "failing-sandbox", project: fixture.project)
            sandbox.hypervisorId = agentID
            sandbox.setStatus(status)
            sandbox.desiredStatus = desired
            sandbox.generation = 1
            sandbox.observedGeneration = 1
            try await sandbox.save(on: app.db)
            return sandbox
        }

        /// Accepts a mutation the way a request does. The dispatch is a no-op:
        /// these tests supply the agent's side themselves.
        func accept<R: FinalizableResource>(
            _ kind: VMOperationKind, on resource: R, applying change: @escaping @Sendable () -> Void
        ) async throws -> ResourceMutation.Accepted {
            try await ResourceMutation(agentDispatch: FakeAgentDispatch(), logger: app.logger).accept(
                kind, on: resource, actor: .user(try fixture.user.requireID()),
                dispatch: .directResolution { _ in }, on: app.db, app: app
            ) { _ in change() }
        }

        @discardableResult
        func report(
            vms: [ObservedVMState] = [], sandboxes: [ObservedSandboxState] = []
        ) async throws -> ObservedStateApplier.UnrecognizedOutcome {
            try await ObservedStateApplier(app: app).apply(
                ObservedStateReport(
                    agentId: agentID, vms: vms, sandboxes: sandboxes,
                    resources: AgentResources(
                        totalCPU: 16, availableCPU: 12, totalMemory: 1 << 34, availableMemory: 1 << 33,
                        totalDisk: 1 << 40, availableDisk: 1 << 39)))
        }

        func operation(_ id: UUID) async throws -> OperationResponse {
            var operation: OperationResponse?
            try await app.test(.GET, "/api/operations/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                operation = try res.content.decode(OperationResponse.self)
            }
            return try #require(operation)
        }

        func history(_ path: String) async throws -> [OperationResponse] {
            var operations: [OperationResponse] = []
            try await app.test(.GET, "/api/\(path)/operations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                operations = try res.content.decode([OperationResponse].self)
            }
            return operations
        }

        func failures(of id: UUID) async throws -> [ResourceEvent] {
            try await ResourceEvent.query(on: app.db)
                .filter(\.$resourceID == id).filter(\.$phase == .failed)
                .sort(\.$targetGeneration).all()
        }
    }

    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        try await withProjectApp(prefix: "verdict") { app, builder, fixture in
            let agentID = try await builder.registerAgent(on: app, named: "verdict-agent", hostname: "test-host")
            try await test(Lab(app: app, builder: builder, fixture: fixture, agentID: agentID))
            await app.backgroundTasks.drain(timeout: .seconds(10))
        }
    }

    private func expectFailed(
        _ operation: OperationResponse, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(operation.status == .failed, sourceLocation: sourceLocation)
        #expect(operation.error == reason, sourceLocation: sourceLocation)
        #expect(operation.completedAt != nil, sourceLocation: sourceLocation)
    }

    // MARK: - The verdict outlives the rollback

    @Test("A VM start that failed still reads as failed, with its reason, after the VM settles")
    func failedVMStartStaysFailed() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let start = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            #expect(try await lab.operation(start.mutationID).status == .pending)

            let failed = ObservedVMState(
                vmId: vmID, status: .shutdown, observedGeneration: 1,
                lastError: "no bootable device", failedGeneration: start.targetGeneration)
            let outcome = try await lab.report(vms: [failed])
            // The start was rolled back, so the agent has something new to fetch.
            #expect(outcome.desiredStateChanged)
            expectFailed(try await lab.operation(start.mutationID), "no bootable device")

            // The agent repeats its error until it gets the rollback.
            #expect(try await lab.report(vms: [failed]).desiredStateChanged == false)

            let rolledBack = try #require(try await VM.find(vmID, on: lab.app.db))
            #expect(rolledBack.generation == start.targetGeneration + 1)
            let settled = try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .shutdown, observedGeneration: rolledBack.generation)
            ])
            #expect(!settled.desiredStateChanged)
            let conditions = try #require(try await VM.find(vmID, on: lab.app.db)).conditions
            #expect(conditions.converged)
            #expect(conditions.degraded == nil)

            expectFailed(try await lab.operation(start.mutationID), "no bootable device")
            let history = try await lab.history("vms/\(vmID)")
            #expect(history.map(\.id) == [start.mutationID])
            expectFailed(try #require(history.first), "no bootable device")
            #expect(try await lab.failures(of: vmID).count == 1)
        }
    }

    @Test("A VM stop that failed still reads as failed after the VM settles as running")
    func failedVMStopStaysFailed() async throws {
        try await withLab { lab in
            let vm = try await lab.vm(status: .running, desired: .running)
            let vmID = try vm.requireID()
            let stop = try await lab.accept(.shutdown, on: vm) { vm.setDesiredStatus(.shutdown) }

            try await lab.report(vms: [
                ObservedVMState(
                    vmId: vmID, status: .running, observedGeneration: 1,
                    lastError: "the guest ignored the power button", failedGeneration: stop.targetGeneration)
            ])
            let rolledBack = try #require(try await VM.find(vmID, on: lab.app.db))
            #expect(rolledBack.desiredStatus == .running)
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .running, observedGeneration: rolledBack.generation)
            ])
            #expect(try #require(try await VM.find(vmID, on: lab.app.db)).conditions.converged)

            expectFailed(try await lab.operation(stop.mutationID), "the guest ignored the power button")
        }
    }

    @Test("A sandbox wake that failed still reads as failed after the sandbox settles as suspended")
    func failedSandboxWakeStaysFailed() async throws {
        try await withLab { lab in
            let sandbox = try await lab.sandbox(status: .suspended, desired: .suspended)
            let sandboxID = try sandbox.requireID()
            let wake = try await lab.accept(.boot, on: sandbox) { sandbox.setDesiredStatus(.running) }

            let outcome = try await lab.report(sandboxes: [
                ObservedSandboxState(
                    sandboxId: sandboxID, status: .suspended, observedGeneration: 1,
                    lastError: "restore failed", failedGeneration: wake.targetGeneration)
            ])
            #expect(outcome.desiredStateChanged)
            let rolledBack = try #require(try await Sandbox.find(sandboxID, on: lab.app.db))
            #expect(rolledBack.desiredStatus == .suspended)
            try await lab.report(sandboxes: [
                ObservedSandboxState(
                    sandboxId: sandboxID, status: .suspended, observedGeneration: rolledBack.generation)
            ])
            let conditions = try #require(try await Sandbox.find(sandboxID, on: lab.app.db)).conditions
            #expect(conditions.degraded == nil)

            expectFailed(try await lab.operation(wake.mutationID), "restore failed")
            expectFailed(
                try #require(try await lab.history("sandboxes/\(sandboxID)").first), "restore failed")
        }
    }

    @Test("A failed start keeps its verdict when a later start succeeds")
    func laterSuccessLeavesTheFailure() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let first = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            try await lab.report(vms: [
                ObservedVMState(
                    vmId: vmID, status: .shutdown, observedGeneration: 1,
                    lastError: "image pull failed", failedGeneration: first.targetGeneration)
            ])

            let retried = try #require(try await VM.find(vmID, on: lab.app.db))
            let second = try await lab.accept(.boot, on: retried) { retried.setDesiredStatus(.running) }
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .running, observedGeneration: second.targetGeneration)
            ])

            expectFailed(try await lab.operation(first.mutationID), "image pull failed")
            #expect(try await lab.operation(second.mutationID).status == .succeeded)
            #expect(try await lab.history("vms/\(vmID)").map(\.status) == [.succeeded, .failed])
        }
    }

    // MARK: - Which requests a failure settles

    @Test("A failure settles the older request the agent never applied, and no finished one")
    func failureSettlesUnobservedRequests() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let done = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .running, observedGeneration: done.targetGeneration)
            ])

            let running = try #require(try await VM.find(vmID, on: lab.app.db))
            let overtaken = try await lab.accept(.pause, on: running) { running.setDesiredStatus(.paused) }
            let failing = try await lab.accept(.shutdown, on: running) { running.setDesiredStatus(.shutdown) }
            try await lab.report(vms: [
                ObservedVMState(
                    vmId: vmID, status: .running, observedGeneration: done.targetGeneration,
                    lastError: "monitor socket closed", failedGeneration: failing.targetGeneration)
            ])
            let rolledBack = try #require(try await VM.find(vmID, on: lab.app.db))
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .running, observedGeneration: rolledBack.generation)
            ])

            #expect(try await lab.operation(done.mutationID).status == .succeeded)
            expectFailed(try await lab.operation(overtaken.mutationID), "monitor socket closed")
            expectFailed(try await lab.operation(failing.mutationID), "monitor socket closed")
        }
    }

    @Test("A request a later success passed by still reads as succeeded")
    func supersededRequestStillSucceeds() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let first = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            let second = try await lab.accept(.shutdown, on: vm) { vm.setDesiredStatus(.shutdown) }
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .shutdown, observedGeneration: second.targetGeneration)
            ])

            #expect(try await lab.operation(first.mutationID).status == .succeeded)
            #expect(try await lab.operation(second.mutationID).status == .succeeded)
            #expect(try await lab.failures(of: vmID).isEmpty)
        }
    }

    @Test("A failure with nothing outstanding does not rewrite a finished operation")
    func laterFaultLeavesTheSuccess() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let start = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .running, observedGeneration: start.targetGeneration)
            ])
            try await lab.report(vms: [
                ObservedVMState(
                    vmId: vmID, status: .running, observedGeneration: start.targetGeneration,
                    lastError: "a disk went away", failedGeneration: start.targetGeneration)
            ])
            #expect(try await lab.failures(of: vmID).isEmpty)
        }
    }

    @Test("A blocked start is not a failure yet, and its deadline records the blocking reason")
    func blockedStartFailsAtItsDeadline() async throws {
        try await withLab { lab in
            let vm = try await lab.vm()
            let vmID = try vm.requireID()
            let start = try await lab.accept(.boot, on: vm) { vm.setDesiredStatus(.running) }
            let reason = "the host has 12 GiB available; this operation requires 64 GiB"
            let outcome = try await lab.report(vms: [
                ObservedVMState(
                    vmId: vmID, status: .shutdown, observedGeneration: 1, lastError: reason,
                    failedGeneration: start.targetGeneration, failureClassification: .blocked)
            ])
            #expect(!outcome.desiredStateChanged)
            #expect(try await lab.failures(of: vmID).isEmpty)

            let blocked = try #require(try await VM.find(vmID, on: lab.app.db))
            blocked.convergenceDeadline = Date().addingTimeInterval(-1)
            try await blocked.save(on: lab.app.db)
            await lab.app.agentMaintenance.sweepStuckConvergence()
            // Every replica runs the sweep, and a second pass adds nothing.
            await lab.app.agentMaintenance.sweepStuckConvergence()

            let rolledBack = try #require(try await VM.find(vmID, on: lab.app.db))
            #expect(rolledBack.generation == start.targetGeneration + 1)
            try await lab.report(vms: [
                ObservedVMState(vmId: vmID, status: .shutdown, observedGeneration: rolledBack.generation)
            ])
            expectFailed(try await lab.operation(start.mutationID), reason)
            #expect(try await lab.failures(of: vmID).count == 1)
        }
    }

    @Test("A start that passes its deadline keeps the timeout as its reason, and the agent is synced")
    func timedOutStartStaysFailed() async throws {
        try await withLab { lab in
            let sandbox = try await lab.sandbox()
            let sandboxID = try sandbox.requireID()
            let start = try await lab.accept(.boot, on: sandbox) { sandbox.setDesiredStatus(.running) }
            sandbox.convergenceDeadline = Date().addingTimeInterval(-1)
            try await sandbox.save(on: lab.app.db)
            let rings = await lab.app.desiredStatePollRegistry.ringCount
            await lab.app.agentMaintenance.sweepStuckConvergence()
            // The sweep rolled the start back, so it wakes the agent.
            #expect(await lab.app.desiredStatePollRegistry.ringCount > rings)

            let rolledBack = try #require(try await Sandbox.find(sandboxID, on: lab.app.db))
            try await lab.report(sandboxes: [
                ObservedSandboxState(
                    sandboxId: sandboxID, status: .stopped, observedGeneration: rolledBack.generation)
            ])
            #expect(
                try #require(try await Sandbox.find(sandboxID, on: lab.app.db)).conditions.degraded == nil)
            expectFailed(
                try await lab.operation(start.mutationID),
                "Timed out: the agent did not converge to generation \(start.targetGeneration) before the deadline")
        }
    }
}
