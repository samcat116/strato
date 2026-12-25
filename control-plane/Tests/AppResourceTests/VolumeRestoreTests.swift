import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Putting a volume back to one of its snapshots (STR-12).
@Suite("Volume Restore Tests", .serialized, .postgresFixture)
struct VolumeRestoreTests {
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let project: Project
        let agentID: String
        let volume: Volume
        let snapshot: VolumeSnapshot
        let token: String

        func restore(
            _ snapshotID: UUID? = nil, as token: String? = nil
        ) async throws -> (status: HTTPStatus, body: String) {
            try await send(.POST, snapshotID ?? snapshot.requireID(), suffix: "/restore", token: token)
        }

        func deleteSnapshot() async throws -> HTTPStatus {
            try await send(.DELETE, snapshot.requireID(), suffix: "", token: nil).status
        }

        private func send(
            _ method: HTTPMethod, _ snapshotID: UUID, suffix: String, token: String?
        ) async throws -> (status: HTTPStatus, body: String) {
            var result: (HTTPStatus, String) = (.internalServerError, "")
            let path = "/api/volumes/\(try volume.requireID())/snapshots/\(snapshotID)\(suffix)"
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
            } afterResponse: { response in
                result = (response.status, response.body.string)
            }
            return result
        }

        func desired() async throws -> DesiredVolumeState {
            let message = try await app.desiredStateAssembler.assemble(agentId: agentID)
            return try #require(message.volumes.values.first)
        }

        func report(generation: Int64, restored: Int64?, error: String? = nil) async throws {
            let resources = AgentResources(
                totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: 1 << 40)
            let state = ObservedVolumeState(
                volumeId: try volume.requireID(), present: true,
                attachment: .file(path: "/volumes/data.qcow2", format: .qcow2), observedGeneration: generation,
                lastError: error, failedGeneration: error == nil ? nil : generation + 1,
                restoreGeneration: restored)
            _ = try await app.observedStateApplier.apply(
                ObservedStateReport(agentId: agentID, vms: [], resources: resources, volumes: [state]))
        }

        func stored() async throws -> Volume {
            try #require(await Volume.find(volume.requireID(), on: app.db))
        }

        /// Attaches the volume to a new VM.
        func attach(status: VMStatus, desired: DesiredVMStatus) async throws -> VM {
            let vm = try await builder.createVM(name: "holder", project: project)
            vm.hypervisorId = agentID
            vm.status = status
            vm.desiredStatus = desired
            try await vm.save(on: app.db)
            volume.$vm.id = try vm.requireID()
            volume.deviceName = "disk1"
            volume.status = .attached
            try await volume.save(on: app.db)
            return vm
        }
    }

    private func withFixture(
        capabilities: [String] = [AgentProtocolCompatibility.volumeRestore],
        _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "restorer", email: "restorer@example.com", isSystemAdmin: true)
            let organization = try await builder.createOrganization(name: "Restore Org")
            let project = try await builder.createProject(
                name: "Restore Project", description: "", organization: organization)
            let agentID = try await builder.registerAgent(
                on: app, named: "restore-agent", protocolCapabilities: capabilities)
            let volume = Volume(
                name: "data", description: "", projectID: try project.requireID(), environment: "development",
                size: 1 << 30, status: .available, createdByID: try user.requireID())
            volume.generation = 1
            volume.observedGeneration = 1
            try await volume.save(on: app.db)
            try await placeVolume(volume, on: agentID, using: app.db)
            let snapshot = VolumeSnapshot(
                name: "before", description: "", volumeID: try volume.requireID(), projectID: try project.requireID(),
                environment: "development", size: 1 << 30, agentId: agentID, createdByID: try user.requireID())
            snapshot.status = .available
            snapshot.observedGeneration = 1
            try await snapshot.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, user: user, project: project, agentID: agentID, volume: volume,
                    snapshot: snapshot, token: try await user.generateAPIKey(on: app.db)))
        }
    }

    @Test("A restore is asked of the agent until the agent reports that very restore")
    func restoreConverges() async throws {
        try await withFixture { fixture in
            #expect(try await !fixture.desired().hasRestore)
            #expect(try await fixture.restore().status == .accepted)

            let desired = try await fixture.desired()
            #expect(desired.generation == 2)
            #expect(desired.restore.generation == 1)
            #expect(desired.restore.snapshotID == (try fixture.snapshot.requireID().uuidString))

            // An agent that doesn't know restores confirms the generation without doing one.
            try await fixture.report(generation: 2, restored: nil)
            try await fixture.report(generation: 2, restored: 0)
            #expect(try await !fixture.stored().conditions.converged)
            #expect(try await fixture.desired().hasRestore)

            try await fixture.report(generation: 2, restored: 1)
            #expect(try await fixture.stored().conditions.converged)
            #expect(try await !fixture.desired().hasRestore)

            #expect(try await fixture.restore().status == .accepted)
            #expect(try await fixture.desired().restore.generation == 2)
        }
    }

    @Test("A snapshot stays while its volume is being restored from it")
    func snapshotIsKeptForItsRestore() async throws {
        try await withFixture { fixture in
            fixture.snapshot.expiresAt = Date().addingTimeInterval(-60)
            try await fixture.snapshot.save(on: fixture.app.db)
            #expect(try await fixture.restore().status == .accepted)

            #expect(try await fixture.deleteSnapshot() == .conflict)
            await SnapshotRetentionSweep.run(app: fixture.app)
            let kept = try await VolumeSnapshot.find(fixture.snapshot.requireID(), on: fixture.app.db)
            #expect(kept?.desiredStatus == .present)

            try await fixture.report(generation: 2, restored: 1)
            #expect(try await fixture.deleteSnapshot() == .accepted)
        }
    }

    @Test("A restore that failed can be asked for again")
    func failedRestoreIsRepeated() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.restore().status == .accepted)
            try await fixture.report(generation: 1, restored: 0, error: "disk full")
            #expect(try await fixture.stored().conditions.degraded != nil)

            #expect(try await fixture.restore().status == .accepted)
            try await fixture.report(generation: 3, restored: 2)
            #expect(try await fixture.stored().conditions.converged)
        }
    }

    @Test("A restore is refused while a VM may write the volume")
    func restoreNeedsAStoppedVM() async throws {
        try await withFixture { fixture in
            let vm = try await fixture.attach(status: .running, desired: .running)
            #expect(try await fixture.restore().status == .conflict)
            // It is shutting down, then starting.
            for (status, desired) in [(VMStatus.running, DesiredVMStatus.shutdown), (.shutdown, .running)] {
                vm.status = status
                vm.desiredStatus = desired
                try await vm.save(on: fixture.app.db)
                #expect(try await fixture.restore().status == .conflict)
            }
            #expect(try await fixture.stored().restoreSnapshotID == nil)

            vm.status = .shutdown
            vm.desiredStatus = .shutdown
            try await vm.save(on: fixture.app.db)
            #expect(try await fixture.restore().status == .accepted)
        }
    }

    @Test("A local restore does not destroy the checkpoints of the volume's VM")
    func restoreKeepsCheckpoints() async throws {
        try await withFixture { fixture in
            let vm = try await fixture.attach(status: .shutdown, desired: .shutdown)
            let checkpoint = VMSnapshot(
                name: "checkpoint", vmID: try vm.requireID(), projectID: try fixture.project.requireID(),
                environment: vm.environment, agentId: fixture.agentID, createdByID: try fixture.user.requireID())
            try await checkpoint.save(on: fixture.app.db)
            let refused = try await fixture.restore()
            #expect(refused.status == .conflict)
            #expect(refused.body.contains("checkpoints"))
        }
    }

    @Test("A restore waits for snapshots and clones that still read the volume")
    func restoreWaitsForCopies() async throws {
        try await withFixture { fixture in
            let capture = VolumeSnapshot(
                name: "second", description: "", volumeID: try fixture.volume.requireID(),
                projectID: try fixture.project.requireID(), environment: "development", size: 1 << 30,
                agentId: fixture.agentID, createdByID: try fixture.user.requireID())
            try await capture.save(on: fixture.app.db)
            #expect(try await fixture.restore(capture.requireID()).status == .conflict)
            #expect(try await fixture.restore().status == .conflict)
            capture.status = .available
            try await capture.save(on: fixture.app.db)

            let clone = Volume(
                name: "clone", description: "", projectID: try fixture.project.requireID(),
                environment: "development", size: 1 << 30, createdByID: try fixture.user.requireID(),
                sourceVolumeID: try fixture.volume.requireID())
            try await clone.save(on: fixture.app.db)
            #expect(try await fixture.restore().status == .conflict)
            clone.status = .available
            try await clone.save(on: fixture.app.db)
            #expect(try await fixture.restore().status == .accepted)
        }
    }

    @Test("A restore needs an agent that knows it, and one of the volume's own snapshots")
    func restoreNeedsAgentAndSnapshot() async throws {
        try await withFixture(capabilities: []) { fixture in
            let refused = try await fixture.restore()
            #expect(refused.status == .conflict)
            #expect(refused.body.contains("update the agent"))
            #expect(try await fixture.restore(UUID()).status == .notFound)
        }
    }

    @Test("Owning a snapshot does not allow overwriting the volume")
    func restoreIsAPermissionOnTheVolume() async throws {
        try await withFixture { fixture in
            let member = try await fixture.builder.createUser(username: "member", email: "member@example.com")
            let memberID = try member.requireID()
            try await RoleBindingService.grant(
                principalType: .user, principalID: memberID, role: .admin, nodeType: .volumeSnapshot,
                nodeID: fixture.snapshot.requireID(), createdBy: nil, on: fixture.app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: memberID, role: .viewer, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: fixture.app.db)
            let token = try await member.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.restore(as: token).status == .forbidden)

            try await RoleBindingService.grant(
                principalType: .user, principalID: memberID, role: .editor, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: fixture.app.db)
            #expect(try await fixture.restore(as: token).status == .accepted)
        }
    }
}
