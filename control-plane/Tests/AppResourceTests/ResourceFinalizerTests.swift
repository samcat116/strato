import AppTestSupport
import Fluent
import Metrics
import MetricsTestKit
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Finalizers (STR-144, ADR 0001 stage 3): `DELETE` marks a workload absent
/// and stamps the cleanup participants its teardown owes, each participant
/// clears its own token from wherever it runs, and the row is removed only when
/// the list empties.
///
/// The agent-absence confirmation is the first participant — the same tombstone
/// dance `DesiredStateReconciliationTests` covers end to end, now expressed as
/// one token among a list. These tests cover the list itself: that it holds the
/// row, that clearing is atomic and idempotent, and that it cannot reap
/// something that was never deleted.
@Suite("Resource Finalizer Tests", .serialized, .postgresFixture)
final class ResourceFinalizerTests {

    /// A token no participant in this build knows about — the stand-in for both
    /// a future participant (`dns.deregister`) and a newer replica's token
    /// arriving mid-upgrade.
    private static let foreign = ResourceFinalizer(rawValue: "test.hold")

    private func withFinalizerApp(
        _ test: (Application, User, Project, VM, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "finalizeruser",
                email: "finalizer@example.com",
                displayName: "Finalizer User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Finalizer Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Finalizer Project",
                description: "Project for finalizer tests",
                organization: org
            )
            let vm = try await builder.createVM(name: "finalizer-vm", project: project)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, vm, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Registers an online in-memory agent and places `hypervisorId` on the
    /// workload, so `DELETE` takes the state-sync path rather than the offline
    /// direct one. Returns the agent's UUID string.
    @discardableResult
    private func placeOnAgent(
        app: Application, vm: VM? = nil, sandbox: Sandbox? = nil,
        named agentName: String = "finalizer-agent"
    ) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: agentName, hostname: "test-host")
        // This suite exercises teardown after a healthy initial inventory.
        await app.agentService.applyObservedStateReport(
            try emptyReport(agentId: agentID), fromAgentKey: agentKey(agentName))
        if let vm {
            vm.hypervisorId = agentID
            try await vm.save(on: app.db)
        }
        if let sandbox {
            sandbox.hypervisorId = agentID
            try await sandbox.save(on: app.db)
        }
        return agentID
    }

    /// A full report that mentions neither VMs nor sandboxes: the agent holds
    /// nothing, which is what confirms a teardown.
    private func emptyReport(agentId: String) throws -> MessageEnvelope {
        try MessageEnvelope(
            message: ObservedStateReport(
                agentId: agentId,
                vms: [],
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 16,
                    totalMemory: 1 << 34, availableMemory: 1 << 34,
                    totalDisk: 1 << 40, availableDisk: 1 << 40
                )
            ))
    }

    // MARK: - Stamping

    @Test("DELETE on a placed VM stamps agent and boot-volume finalizers")
    func deleteStampsAgentAbsent() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()

            try await app.test(.DELETE, "/api/vms/\(vmID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            // The row provably outlives the DELETE — the property that makes
            // `ResourceOperation`'s FK-lessness unnecessary.
            let terminating = try #require(try await VM.find(vmID, on: app.db))
            #expect(terminating.desiredStatus == .absent)
            #expect(
                terminating.finalizers == [
                    ResourceFinalizer.agentAbsent.rawValue,
                    ResourceFinalizer.bootVolumeAbsent.rawValue,
                ])
        }
    }

    @Test("A second DELETE does not resurrect a token its participant already cleared")
    func restampingDoesNotResurrectClearedTokens() async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            vm.finalizers = [ResourceFinalizer.agentAbsent.rawValue, Self.foreign.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)

            try await ResourceFinalizerService.clear(.agentAbsent, from: vm, on: app.db, app: app)

            // Already terminating: the stamp is a no-op, not a fresh list.
            try await ResourceFinalizerService.stampForDeletion(vm, on: app.db)
            #expect(vm.finalizers == [Self.foreign.rawValue])
        }
    }

    // MARK: - A delete can't be undone (STR-430)

    @Test(
        "A VM being deleted refuses every power action",
        arguments: [
            (VMStatus.shutdown, "start"), (.running, "start"), (.running, "stop"), (.running, "pause"),
            (.running, "restart"), (.paused, "resume"),
        ])
    func deletingVMRefusesPowerActions(status: VMStatus, action: String) async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            vm.setStatus(status)
            try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            let headers: HTTPHeaders = ["Authorization": "Bearer \(token)"]

            try await app.test(.DELETE, "/api/vms/\(vmID)", headers: headers) { res in
                #expect(res.status == .accepted)
            }
            let deleting = try #require(try await VM.find(vmID, on: app.db))

            try await app.test(.POST, "/api/vms/\(vmID)/\(action)", headers: headers) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("being deleted"))
            }

            let after = try #require(try await VM.find(vmID, on: app.db))
            #expect(after.desiredStatus == .absent)
            #expect(after.generation == deleting.generation)
        }
    }

    @Test(
        "A sandbox being deleted refuses every power action",
        arguments: [(SandboxStatus.stopped, "start"), (.running, "stop"), (.running, "restart")])
    func deletingSandboxRefusesPowerActions(status: SandboxStatus, action: String) async throws {
        try await withFinalizerApp { app, _, project, _, token in
            let sandbox = try await TestDataBuilder(db: app.db).createSandbox(
                name: "deleting-sbx", project: project)
            sandbox.setStatus(status)
            try await self.placeOnAgent(app: app, sandbox: sandbox)
            let sandboxID = try sandbox.requireID()
            let headers: HTTPHeaders = ["Authorization": "Bearer \(token)"]

            try await app.test(.DELETE, "/api/sandboxes/\(sandboxID)", headers: headers) { res in
                #expect(res.status == .accepted)
            }
            try await app.test(.POST, "/api/sandboxes/\(sandboxID)/\(action)", headers: headers) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("being deleted"))
            }

            let after = try #require(try await Sandbox.find(sandboxID, on: app.db))
            #expect(after.desiredStatus == .absent)
        }
    }

    /// What a start accepted during a delete left behind: a VM that is meant to
    /// run, with its boot volume gone.
    @Test("DELETE removes a VM whose boot volume is already gone, also when repeated")
    func deleteWithoutBootVolume() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            // The token stays on a live VM only if its boot volume's reap
            // never cleared it.
            vm.finalizers = [
                ResourceFinalizer.agentAbsent.rawValue, ResourceFinalizer.bootVolumeAbsent.rawValue,
            ]
            vm.setFixtureDesiredStatus(.running)
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()

            for _ in 1...2 {
                try await app.test(
                    .DELETE, "/api/vms/\(vmID)", headers: ["Authorization": "Bearer \(token)"]
                ) { res in
                    #expect(res.status == .accepted)
                }
                let deleting = try #require(try await VM.find(vmID, on: app.db))
                #expect(deleting.desiredStatus == .absent)
                #expect(deleting.finalizers == [ResourceFinalizer.agentAbsent.rawValue])
            }

            await app.agentService.applyObservedStateReport(
                try self.emptyReport(agentId: agentID), fromAgentKey: agentKey("finalizer-agent"))

            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) != nil)
        }
    }

    /// Occupy the real admission path without checking out a connection.
    private func holdInventorySlots(_ app: Application) async throws -> @Sendable () -> Void {
        let service = app.agentService
        let databases = try app.eventLoopGroup.makeIterator().map { loop in
            try #require(app.databases.database(logger: app.logger, on: loop))
        }
        let slots = await service.inventorySlotsPerLoop
        try #require(slots > 0)
        var releases: [AsyncStream<Void>.Continuation] = []
        for db in databases {
            for _ in 0..<slots {
                let (gate, release) = AsyncStream<Void>.makeStream()
                releases.append(release)
                try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
                    Task {
                        do {
                            try await service.withFinalizerSlot(on: db) {
                                ready.resume()
                                for await _ in gate {}
                            }
                        } catch {
                            ready.resume(throwing: error)
                        }
                    }
                }
            }
        }
        return { [releases] in releases.forEach { $0.finish() } }
    }

    @Test("A matching queued boot defers timeout only within the grace period", arguments: [false, true])
    func queuedBoot(pastGrace: Bool) async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            vm.setFixtureDesiredStatus(.running)
            vm.generation = 2
            let deadline = Date().addingTimeInterval(30)
            vm.convergenceDeadline = deadline
            try await vm.save(on: app.db)
            let envelope = try MessageEnvelope(
                message: ObservedStateReport(
                    agentId: agentID,
                    vms: [ObservedVMState(vmId: vmID, status: .running, observedGeneration: 2)],
                    resources: AgentResources(
                        totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
                        totalDisk: 1 << 40, availableDisk: 1 << 40)))
            let service = app.agentService
            let release = try await self.holdInventorySlots(app)
            defer { release() }
            let task = await service.enqueueObservedStateReport(envelope, fromAgentKey: agentKey("finalizer-agent"))
            try await service.waitForInventoryWaiter()
            let host = try #require(UUID(uuidString: agentID))
            let session = try #require(try await InventorySessionFence.current(agentID: host, on: app.db))
            #expect(
                await app.coordination.hasQueuedObservation(
                    agentID: host, session: session, vmID: vmID, generation: 2))
            #expect(
                !(await app.coordination.hasQueuedObservation(
                    agentID: host, session: session, vmID: vmID, generation: 3)))
            #expect(
                !(await app.coordination.hasQueuedObservation(
                    agentID: host, session: UUID(), vmID: vmID, generation: 2)))
            let sweepDate = deadline.addingTimeInterval(pastGrace ? 301 : 1)
            await app.agentMaintenance.sweepStuckConvergence(at: .testing(sweepDate))
            if pastGrace {
                let expired = try #require(try await VM.find(vmID, on: app.db))
                #expect(expired.convergenceDeadline == nil)
                task.cancel()
                release()
                await task.value
                return
            }
            #expect(try await VM.find(vmID, on: app.db)?.convergenceDeadline != nil)
            release()
            await task.value
            let settled = try #require(try await VM.find(vmID, on: app.db))
            #expect(settled.status == .running)
            #expect(settled.generation == 2)
            #expect(settled.observedGeneration == 2)
            #expect(settled.convergenceDeadline == nil)
            #expect(
                !(await app.coordination.hasQueuedObservation(
                    agentID: host, session: session, vmID: vmID, generation: 2)))
        }
    }

    @Test("Shutdown cancels a queued offline DELETE and the sweep resumes it", arguments: [false, true])
    func resumeOfflineDelete(bootVolume: Bool) async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            let vmID = try vm.requireID()
            vm.hypervisorId = UUID().uuidString
            try await vm.save(on: app.db)
            if bootVolume { try await attachBootVolume(to: vm, on: nil, using: app.db) }
            let service = app.agentService
            let release = try await self.holdInventorySlots(app)
            defer { release() }
            try await app.test(
                .DELETE, "/api/vms/\(vmID)", headers: ["Authorization": "Bearer \(token)"]
            ) { res in #expect(res.status == .accepted) }
            try await service.waitForInventoryWaiter()
            await app.backgroundTasks.drain(timeout: .zero, cancellationGrace: .seconds(2))
            #expect(await service.inventoryWaiterCount == 0)
            release()
            let pending = try #require(try await VM.find(vmID, on: app.db))
            #expect(pending.finalizers.contains(ResourceFinalizer.offlineReap.rawValue))
            try await service.waitForFreeInventorySlots()
            // An older replica can keep confirming absence without recognizing
            // the offline token. Each confirmation refreshes updated_at.
            for _ in 0..<3 {
                _ = try await ResourceFinalizerService.clear(.agentAbsent, from: pending, on: app.db, app: app)
            }
            await app.agentMaintenance.sweepOrphanedTerminatingResources()
            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) != nil)
        }
    }

    @Test("An agent that returns finishes an interrupted offline DELETE", arguments: [1, 3])
    func returningAgentFinishesOfflineDelete(reports: Int) async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            // What an offline DELETE leaves behind when its replica stops.
            vm.finalizers = [ResourceFinalizer.offlineReap.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)
            for _ in 0..<reports {
                // Each report comes sooner than the sweep's minimum age.
                try await self.backdate(VM.self, id: vmID, bySeconds: 600, on: app.db)
                await app.agentService.applyObservedStateReport(
                    try self.emptyReport(agentId: agentID), fromAgentKey: agentKey("finalizer-agent"))
                await app.agentMaintenance.sweepOrphanedTerminatingResources()
            }
            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) != nil)
        }
    }

    @Test("Repeated VM absence without volume inventory preserves the offline boot cleanup")
    func returningAgentWithoutVolumeInventory() async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            let boot = try await attachBootVolume(to: vm, on: agentID, using: app.db)
            let bootID = try boot.requireID()
            boot.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            boot.setFixtureDesiredStatus(.absent)
            try await boot.save(on: app.db)
            vm.setFixtureDesiredStatus(.absent)
            vm.finalizers = [ResourceFinalizer.offlineReap.rawValue, ResourceFinalizer.bootVolumeAbsent.rawValue]
            try await vm.save(on: app.db)

            let report = try self.emptyReport(agentId: agentID)
            for _ in 0..<3 {
                await app.agentService.applyObservedStateReport(report, fromAgentKey: agentKey("finalizer-agent"))
            }
            let pending = try #require(try await VM.find(vmID, on: app.db))
            #expect(pending.finalizers.contains(ResourceFinalizer.offlineReap.rawValue))
            await app.agentMaintenance.sweepOrphanedTerminatingResources()
            #expect(try await Volume.find(bootID, on: app.db) == nil)
            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) != nil)
        }
    }

    @Test("An offline retry cannot clear an online delete or its boot volume")
    func staleOfflineRetry() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            let boot = try await attachBootVolume(to: vm, on: agentID, using: app.db)
            try await app.test(
                .DELETE, "/api/vms/\(vmID)", headers: ["Authorization": "Bearer \(token)"]
            ) { res in #expect(res.status == .accepted) }

            let pending = try #require(try await VM.find(vmID, on: app.db))
            #expect(pending.finalizers.contains(ResourceFinalizer.agentAbsent.rawValue))
            let result = try await ResourceFinalizerService.retryAbandonedOfflineVM(
                vmID: vmID, on: app.db, app: app)
            #expect(result == .held(pending.finalizers))
            #expect(try await Volume.find(boot.requireID(), on: app.db) != nil)
            #expect(try await VM.find(vmID, on: app.db)?.finalizers == pending.finalizers)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) == nil)
        }
    }

    @Test("The orphan sweep leaves an offline DELETE for later while every slot is taken", .timeLimit(.minutes(1)))
    func sweepDoesNotQueue() async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            let vmID = try vm.requireID()
            vm.hypervisorId = UUID().uuidString
            vm.finalizers = [ResourceFinalizer.offlineReap.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)
            try await self.backdate(VM.self, id: vmID, bySeconds: 600, on: app.db)
            let release = try await self.holdInventorySlots(app)
            defer { release() }
            let sweep = Task { await app.agentMaintenance.sweepOrphanedTerminatingResources() }
            let finished = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await sweep.value; return true
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5)); sweep.cancel(); return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            #expect(finished)
            #expect(try await VM.find(vmID, on: app.db) != nil)
        }
    }

    @Test("Inventory waits before checkout and resumes a pending DELETE after admission")
    func inventoryAdmission() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            let agentID = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()
            let report = try self.emptyReport(agentId: agentID)
            let service = app.agentService
            let release = try await self.holdInventorySlots(app)
            defer { release() }

            try await app.test(
                .DELETE, "/api/vms/\(vmID)", headers: ["Authorization": "Bearer \(token)"]
            ) { res in
                #expect(res.status == .accepted)
            }
            let task = await service.enqueueObservedStateReport(report, fromAgentKey: agentKey("finalizer-agent"))
            try await service.waitForInventoryWaiter()
            let waiting = await service.inventoryWaiterCount
            let before = try? await VM.find(vmID, on: app.db)
            release()
            await task.value

            #expect(waiting == 1)
            #expect(before?.desiredStatus == .absent)
            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) != nil)
        }
    }

    @Test("A VM reap forwards its doorbell to the report only after commit")
    func deferredReapDoorbell() async throws {
        struct Rollback: Error {}
        try await withFinalizerApp { app, _, _, vm, _ in
            let vmID = try vm.requireID()
            let agentID = UUID().uuidString
            vm.hypervisorId = agentID
            vm.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)

            let report = DeferredDoorbells()
            try await DeferredDoorbells.$current.withValue(report) {
                await #expect(throws: Rollback.self) {
                    try await app.db.finalizingTransaction(app: app) { tx -> Void in
                        let result = try await ResourceFinalizerService.clear(
                            .agentAbsent, from: vm, on: tx, app: app)
                        #expect(result == .reaped)
                        #expect(report.take().agents.isEmpty)
                        throw Rollback()
                    }
                }
                #expect(report.take().agents.isEmpty)
                let retry = try #require(try await VM.find(vmID, on: app.db))
                _ = try await app.observedStateApplier.withLockedCurrent(
                    retry, reportedBy: agentID, on: app.db
                ) { locked, tx in
                    let result = try await ResourceFinalizerService.clear(
                        .agentAbsent, from: locked, on: tx, app: app)
                    #expect(result == .reaped)
                    #expect(report.take().agents.isEmpty)
                }
            }
            #expect(report.take().agents == [agentID])
            #expect(report.take().agents.isEmpty)
            #expect(try await VM.find(vmID, on: app.db) == nil)
        }
    }

    @Test("DELETE removes a VM with no boot volume when its agent is offline")
    func offlineDeleteWithoutBootVolume() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            vm.hypervisorId = UUID().uuidString
            try await vm.save(on: app.db)
            let vmID = try vm.requireID()

            try await app.test(
                .DELETE, "/api/vms/\(vmID)", headers: ["Authorization": "Bearer \(token)"]
            ) { res in
                #expect(res.status == .accepted)
            }
            await app.backgroundTasks.drain(timeout: .seconds(10))

            #expect(try await VM.find(vmID, on: app.db) == nil)
        }
    }

    // MARK: - Clearing and reaping

    @Test("Offline VM abandonment reaps the boot volume and VM as one operation")
    func offlineAbandonmentResolvesBothRows() async throws {
        try await withFinalizerApp { app, user, project, vm, _ in
            let vmID = try vm.requireID()
            vm.hypervisorId = UUID().uuidString
            vm.finalizers = [
                ResourceFinalizer.offlineReap.rawValue,
                ResourceFinalizer.bootVolumeAbsent.rawValue,
            ]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)

            let boot = Volume(
                name: "offline-boot", description: "", projectID: try project.requireID(),
                environment: vm.environment, size: vm.disk, format: .qcow2,
                volumeType: .boot, status: .attached, createdByID: try user.requireID())
            boot.$vm.id = vmID
            boot.deviceName = VolumeDeviceName.disk(0).rawValue
            boot.bootOrder = 0
            boot.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            boot.setDesiredStatus(.absent)
            try await boot.save(on: app.db)
            let bootID = try boot.requireID()

            let outcome = try await ResourceFinalizerService.abandonOfflineVM(
                vmID: vmID, on: app.db, app: app)

            #expect(outcome == .reaped)
            #expect(try await VM.find(vmID, on: app.db) == nil)
            #expect(try await Volume.find(bootID, on: app.db) == nil)
        }
    }

    @Test("An abandonment that rolls back is timed only when its retry goes through")
    func rolledBackAbandonmentIsNotTimed() async throws {
        try await withFinalizerApp { app, user, project, vm, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let vmID = try vm.requireID()
            vm.hypervisorId = UUID().uuidString
            vm.finalizers = [
                ResourceFinalizer.offlineReap.rawValue,
                ResourceFinalizer.bootVolumeAbsent.rawValue,
            ]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)
            let boot = Volume(
                name: "rolled-back-boot", description: "", projectID: try project.requireID(),
                environment: vm.environment, size: vm.disk, format: .qcow2,
                volumeType: .boot, status: .attached, createdByID: try user.requireID())
            boot.$vm.id = vmID
            boot.deviceName = VolumeDeviceName.disk(0).rawValue
            boot.bootOrder = 0
            boot.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            boot.setDesiredStatus(.absent)
            try await boot.save(on: app.db)
            let bootID = try boot.requireID()
            for (kind, id) in [(OperationResourceKind.virtualMachine, vmID), (.volume, bootID)] {
                _ = try await ResourceEvent.record(
                    .delete, resourceKind: kind, resourceID: id, actor: .system,
                    scope: try await ResourceEvent.scope(of: kind, id: id, on: app.db), on: app.db)
            }

            // The volume is reaped first, so this fails after its delete.
            try await sql.raw(
                """
                CREATE FUNCTION refuse_vm_delete() RETURNS trigger LANGUAGE plpgsql
                AS $$ BEGIN RAISE EXCEPTION 'refused'; END $$
                """
            ).run()
            try await sql.raw(
                """
                CREATE TRIGGER refuse_vm_delete BEFORE DELETE ON vms
                FOR EACH ROW EXECUTE FUNCTION refuse_vm_delete()
                """
            ).run()

            let metrics = TestMetrics()
            func timedDeletes() -> [String] {
                metrics.timers
                    .filter { $0.label == Telemetry.mutationDurationMetric }
                    .flatMap { timer in
                        timer.values.map { _ in timer.dimensions.first { $0.0 == "kind" }?.1 ?? "" }
                    }
                    .sorted()
            }
            try await withMetricsFactory(metrics) {
                await #expect(throws: (any Error).self) {
                    try await ResourceFinalizerService.abandonOfflineVM(vmID: vmID, on: app.db, app: app)
                }
                #expect(try await Volume.find(bootID, on: app.db) != nil)
                #expect(timedDeletes().isEmpty)

                try await sql.raw("DROP TRIGGER refuse_vm_delete ON vms").run()
                let outcome = try await ResourceFinalizerService.abandonOfflineVM(
                    vmID: vmID, on: app.db, app: app)
                #expect(outcome == .reaped)
            }
            #expect(timedDeletes() == ["vm", "volume"])
        }
    }

    @Test("An outstanding finalizer holds the row after the agent confirms absence")
    func outstandingFinalizerHoldsTheRow() async throws {
        try await withFinalizerApp { app, _, _, vm, _ in
            let agentId = try await self.placeOnAgent(app: app, vm: vm)
            let vmID = try vm.requireID()

            vm.finalizers = [ResourceFinalizer.agentAbsent.rawValue, Self.foreign.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)

            // The agent confirms teardown: its own token goes, the row does not.
            await app.agentService.applyObservedStateReport(
                try self.emptyReport(agentId: agentId), fromAgentKey: agentKey("finalizer-agent"))

            let held = try #require(try await VM.find(vmID, on: app.db))
            #expect(held.finalizers == [Self.foreign.rawValue])

            // The last participant clears, and the row goes with it.
            let outcome = try await ResourceFinalizerService.clear(
                Self.foreign, from: held, on: app.db, app: app)
            #expect(outcome == .reaped)
            #expect(try await VM.find(vmID, on: app.db) == nil)
        }
    }

    @Test("Clearing a token reaps only a terminating row that owes nothing else, and only once")
    func clearingReapsOnlyWhatIsDone() async throws {
        try await withFinalizerApp { app, _, project, _, _ in
            let builder = TestDataBuilder(db: app.db)
            let agentAbsent = ResourceFinalizer.agentAbsent.rawValue
            let foreign = Self.foreign.rawValue
            let cases:
                [(
                    name: String, finalizers: [String], desired: DesiredVMStatus,
                    outcome: ResourceFinalizerService.ClearOutcome
                )] = [
                    ("last-token", [agentAbsent], .absent, .reaped),
                    ("live", [agentAbsent], .running, .notTerminating),
                    ("unstamped-token", [foreign], .absent, .held([foreign])),
                    // Exactly the state a crash between the token's commit and the
                    // row's leaves behind — the case the two-commit design leans on.
                    ("empty-after-crash", [], .absent, .reaped),
                ]
            for (name, finalizers, desired, expected) in cases {
                let vm = try await builder.createVM(name: name, project: project)
                vm.finalizers = finalizers
                vm.setFixtureDesiredStatus(desired)
                try await vm.save(on: app.db)

                let outcome = try await ResourceFinalizerService.clear(
                    .agentAbsent, from: vm, on: app.db, app: app)
                #expect(outcome == expected, "\(name)")
                let remaining = try await VM.find(vm.requireID(), on: app.db)
                #expect(remaining?.finalizers == (expected == .reaped ? nil : finalizers), "\(name)")

                if expected == .reaped {
                    // The participant's trigger repeats (every observed-state
                    // report omits a torn-down VM), so a second clear against a
                    // reaped row must be a quiet no-op — and must not claim a
                    // second removal, or the direct path would report a delete it
                    // did not perform.
                    let second = try await ResourceFinalizerService.clear(
                        .agentAbsent, from: vm, on: app.db, app: app)
                    #expect(second == .alreadyGone, "\(name)")
                }
            }
        }
    }

    // MARK: - The direct path (offline agent)

    @Test("An offline agent's VM is reaped by the direct path, and the reap records it")
    func offlineAgentDirectPathReaps() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            // Placed on an agent that was never registered: online lookup
            // fails, so DELETE takes the direct path rather than state sync.
            vm.hypervisorId = UUID().uuidString
            try await vm.save(on: app.db)
            let vmID = try vm.requireID()

            try await app.test(.DELETE, "/api/vms/\(vmID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            await app.backgroundTasks.drain(timeout: .seconds(10))

            #expect(try await VM.find(vmID, on: app.db) == nil)
            let terminal = try #require(try await self.deletionCompleted(for: vmID, on: app.db))
            #expect(terminal.mutation == .delete)
        }
    }

    @Test("The direct path records nothing terminal while another finalizer holds the row")
    func offlineAgentDirectPathRecordsNothingWhenHeld() async throws {
        try await withFinalizerApp { app, _, _, vm, token in
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            vm.hypervisorId = UUID().uuidString
            vm.finalizers = [ResourceFinalizer.agentAbsent.rawValue, Self.foreign.rawValue]
            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)
            let vmID = try vm.requireID()

            try await app.test(.DELETE, "/api/vms/\(vmID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            await app.backgroundTasks.drain(timeout: .seconds(10))

            // Force-clearing the agent's token does not finish the delete, so
            // nothing may record that it did — a client polling the delete
            // would otherwise be told a still-standing row is gone.
            let held = try #require(try await VM.find(vmID, on: app.db))
            #expect(held.finalizers == [Self.foreign.rawValue])
            #expect(try await self.deletionCompleted(for: vmID, on: app.db) == nil)
        }
    }

    // MARK: - The orphan backstop

    @Test("The sweep reaps an old terminating row that owes nothing, and leaves held and live rows")
    func sweepReapsOrphanedTerminatingRows() async throws {
        try await withFinalizerApp { app, _, project, live, _ in
            let builder = TestDataBuilder(db: app.db)
            let orphaned = try await builder.createVM(name: "orphaned", project: project)
            orphaned.finalizers = []
            let held = try await builder.createVM(name: "held", project: project)
            held.finalizers = [Self.foreign.rawValue]
            for vm in [orphaned, held] {
                vm.setFixtureDesiredStatus(.absent)
                try await vm.save(on: app.db)
            }
            for vm in [orphaned, held, live] {
                try await self.backdate(VM.self, id: vm.requireID(), bySeconds: 600, on: app.db)
            }

            await app.agentMaintenance.sweepOrphanedTerminatingResources()

            #expect(try await VM.find(orphaned.requireID(), on: app.db) == nil)
            let stillHeld = try #require(try await VM.find(held.requireID(), on: app.db))
            #expect(stillHeld.finalizers == [Self.foreign.rawValue])
            #expect(try await VM.find(live.requireID(), on: app.db) != nil)
        }
    }

    // MARK: - Sandboxes

    @Test("Sandboxes take the same path: stamped on DELETE, reaped on confirmation")
    func sandboxFinalizersMirrorVMs() async throws {
        try await withFinalizerApp { app, _, project, _, token in
            let builder = TestDataBuilder(db: app.db)
            let sandbox = try await builder.createSandbox(name: "finalizer-sbx", project: project)
            let agentId = try await self.placeOnAgent(app: app, sandbox: sandbox)
            let sandboxID = try sandbox.requireID()

            try await app.test(.DELETE, "/api/sandboxes/\(sandboxID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            let terminating = try #require(try await Sandbox.find(sandboxID, on: app.db))
            #expect(terminating.desiredStatus == .absent)
            #expect(terminating.finalizers == [ResourceFinalizer.agentAbsent.rawValue])

            await app.agentService.applyObservedStateReport(
                try self.emptyReport(agentId: agentId), fromAgentKey: agentKey("finalizer-agent"))

            #expect(try await Sandbox.find(sandboxID, on: app.db) == nil)
        }
    }

    @Test("The expiry sweep stamps finalizers like a user-initiated delete")
    func expirySweepStampsFinalizers() async throws {
        try await withFinalizerApp { app, _, project, _, _ in
            let builder = TestDataBuilder(db: app.db)
            let sandbox = try await builder.createSandbox(name: "expiring-sbx", project: project)
            // Online agent, so the sweep takes the state-sync path and the row
            // waits for the agent's confirmation rather than going directly.
            try await self.placeOnAgent(app: app, sandbox: sandbox)
            let sandboxID = try sandbox.requireID()

            sandbox.ttlSeconds = 60
            sandbox.createdAt = Date().addingTimeInterval(-120)
            try await sandbox.save(on: app.db)

            await app.agentMaintenance.sweepExpiredSandboxes()

            let terminating = try #require(try await Sandbox.find(sandboxID, on: app.db))
            #expect(terminating.desiredStatus == .absent)
            #expect(terminating.finalizers == [ResourceFinalizer.agentAbsent.rawValue])
        }
    }

    // MARK: - Helpers

    /// The terminal `resource_events` row the reap appends — the delete's
    /// completion signal now that there is no operation row to succeed
    /// (STR-147).
    private func deletionCompleted(for resourceID: UUID, on db: any Database) async throws
        -> ResourceEvent?
    {
        try await ResourceEvent.latest(
            .completed, resourceKind: .virtualMachine, resourceID: resourceID, on: db)
    }

    /// Ages a row's `updatedAt` past a sweep's budget. Raw SQL because Fluent
    /// stamps `updatedAt` on every save, so it cannot be backdated through the
    /// model the way `createdAt` can.
    private func backdate<M: Model>(
        _ type: M.Type, id: UUID, bySeconds seconds: TimeInterval, on db: any Database
    ) async throws {
        let sql = try #require(db as? any SQLDatabase)
        try await sql.raw(
            """
            UPDATE \(ident: M.schema)
            SET updated_at = \(bind: Date().addingTimeInterval(-seconds))
            WHERE id = \(bind: id)
            """
        ).run()
    }
}

private extension AgentService {
    var inventoryWaiterCount: Int {
        inventoryPools.values.reduce(0) { $0 + $1.waiters.count }
    }

    func waitForInventoryWaiter() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while inventoryWaiterCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(inventoryWaiterCount > 0)
    }

    func waitForFreeInventorySlots() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while inventoryPools.values.contains(where: { $0.active > 0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(inventoryPools.values.allSatisfy { $0.active == 0 })
    }
}
