import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Regression tests for issue #747: `POST /api/volumes/:id/snapshot` used to
/// admit an **attached** volume. The filesystem backend's snapshot is a qcow2
/// overlay whose backing file is the volume, and nothing redirects the running
/// QEMU's active layer onto that overlay — the guest keeps writing the same
/// base the overlay reads through, so the "snapshot" never diverges from the
/// live volume. The operation reported success and returned a valid-looking
/// path for a snapshot that captured nothing.
///
/// The default request must keep refusing an attached local volume.
@Suite("Volume Snapshot Guard Tests", .serialized, .postgresFixture)
struct VolumeSnapshotGuardTests {

    /// Boots a test app with an admin caller and one volume in `status`,
    /// provisioned onto a (non-existent) agent so the request reaches the
    /// hypervisor round-trip when the status guard lets it through.
    private func withVolume(
        status: VolumeStatus,
        attachedToVM: Bool = false,
        _ test: (Application, Volume, String) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "snapshot-guard-admin",
                email: "snapshot-guard-admin@example.com",
                displayName: "Snapshot Guard Admin",
                isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let org = try await builder.createOrganization(name: "Snapshot Guard Org")
            try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")
            admin.currentOrganizationId = org.id
            try await admin.save(on: app.db)
            let project = try await builder.createProject(
                name: "Snapshot Guard Project",
                description: "Project for the attached-snapshot guard",
                organization: org)

            let volume = Volume(
                name: "guard-volume",
                description: "volume under the snapshot guard",
                projectID: project.id!, environment: "development",
                size: 10 * 1024 * 1024 * 1024,
                status: status,
                createdByID: admin.id!)
            if attachedToVM {
                let vm = try await builder.createVM(name: "guard-vm", project: project)
                volume.$vm.id = vm.id
                volume.deviceName = "disk1"
            }
            try await volume.save(on: app.db)
            try await placeVolume(
                volume,
                on: "agent-that-is-not-connected",
                at: "/var/lib/strato/volumes/guard/volume.qcow2",
                using: app.db
            )

            try await test(app, volume, token)
        }
    }

    private func snapshotBody() -> CreateSnapshotRequest {
        CreateSnapshotRequest(name: "guard-snapshot", description: "taken under test", ttlSeconds: nil)
    }

    @Test("Quiescence is never silently downgraded to a crash point")
    func rejectQuiesced() async throws {
        try await withVolume(status: .available) { app, volume, token in
            try await app.test(.POST, "/api/volumes/\(volume.id!)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                var body = self.snapshotBody()
                body.consistency = "quiesced"
                try req.content.encode(body)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            #expect(try await VolumeSnapshot.query(on: app.db).count() == 0)
        }
    }

    @Test("Running boot disk requires explicit crash consistency and agent capability", arguments: [true, false])
    func liveBackup(capable: Bool) async throws {
        try await withVolume(status: .available) { app, volume, token in
            let builder = TestDataBuilder(db: app.db)
            let agent = try await builder.registerAgent(
                on: app, named: "backup-host",
                hypervisors: [
                    HypervisorSupport(type: .qemu, available: true, accelerated: true, supportsSnapshots: true)
                ],
                protocolCapabilities: capable ? [AgentProtocolCompatibility.liveVolumeBackup] : [])
            let project = try #require(try await Project.find(volume.$project.id, on: app.db))
            let vm = try await builder.createVM(name: "backup-vm", project: project)
            vm.hypervisorId = agent
            vm.hypervisorType = .qemu
            vm.status = .running
            vm.desiredStatus = .running
            vm.observedGeneration = vm.generation
            try await vm.save(on: app.db)
            let boot = try await attachBootVolume(to: vm, on: agent, using: app.db)
            let path = "/api/volumes/\(try boot.requireID())/snapshot"
            for explicit in [false, true] {
                try await app.test(.POST, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    var body = self.snapshotBody()
                    if explicit { body.consistency = "crashConsistent" }
                    try req.content.encode(body)
                } afterResponse: { res in
                    #expect(res.status == (capable && explicit ? .accepted : .conflict))
                }
            }
            let rows = try await VolumeSnapshot.query(on: app.db).all()
            #expect(rows.count == (capable ? 1 : 0))
            guard capable else { return }
            let row = try #require(rows.first)
            #expect(row.liveBackupVMID == vm.id)
            #expect(SnapshotResponse(from: row).consistency == nil)
            let desired = try await app.desiredStateAssembler.assemble(agentId: agent)
            let snapshot = try #require(desired.snapshots.values.first)
            #expect(snapshot.capture.liveBackup)
            #expect(snapshot.capture.attachedVmID == vm.id?.uuidString)
            await #expect(throws: Abort.self) {
                try await VMMigrationFreeze.requireSettled(vmID: vm.requireID(), on: app.db)
            }
            row.applyCapturedFacts(ObservedSnapshotFacts(sizeBytes: 4096, storagePath: "/test/copy.qcow2"))
            try await row.save(on: app.db)
            #expect(SnapshotResponse(from: row).consistency == "crashConsistent")
            try await VMMigrationFreeze.requireSettled(vmID: vm.requireID(), on: app.db)
        }
    }

    @Test("Snapshotting a stopped VM's attached volume is refused with 409")
    func attachedVolumeIsRefused() async throws {
        try await withVolume(status: .attached, attachedToVM: true) { app, volume, token in
            try await app.test(.POST, "/api/volumes/\(volume.id!)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(self.snapshotBody())
            } afterResponse: { res in
                // Before the fix this returned 200 with a snapshot whose
                // content tracked the live volume forever.
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("detach the volume first"))
            }

            // A refused request leaves no half-built snapshot behind, and the
            // volume never enters `.snapshotting`.
            let snapshotCount = try await VolumeSnapshot.query(on: app.db).count()
            #expect(snapshotCount == 0)
            let reloaded = try #require(try await Volume.find(volume.id, on: app.db))
            #expect(reloaded.status == .attached)
        }
    }

    @Test("Cloning a running VM's attached volume is refused with 409")
    func runningAttachedVolumeCannotBeCloned() async throws {
        try await withVolume(status: .attached, attachedToVM: true) { app, volume, token in
            let vm = try #require(try await VM.find(volume.$vm.id, on: app.db))
            vm.status = .running
            vm.desiredStatus = .running
            try await vm.save(on: app.db)

            // Clone admission allows a stopped attachment because the agent
            // serializes the copy with that VM. A running attachment is still
            // unsafe: `qemu-img convert` would race guest writes.
            try await app.test(.POST, "/api/volumes/\(volume.id!)/clone") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(CloneVolumeRequest(name: "guard-clone", description: nil))
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("only while its VM is shut down"))
            }

            let volumeCount = try await Volume.query(on: app.db).count()
            #expect(volumeCount == 1)
        }
    }

    /// The status guard admits it and the *capture-admission* guard is what
    /// refuses next: no agent is registered in this suite, so nothing could
    /// converge the artifact (STR-150). Distinguishing the two messages is the
    /// point — a caller told "detach the volume first" when the real problem is
    /// an unreachable agent would do the wrong thing about it.
    @Test("Snapshotting a detached volume passes the status guard")
    func detachedVolumeIsAdmitted() async throws {
        try await withVolume(status: .available) { app, volume, token in
            try await app.test(.POST, "/api/volumes/\(volume.id!)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(self.snapshotBody())
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(!res.body.string.contains("detach the volume first"))
            }

            // Nothing was admitted, so no row was inserted — and the volume,
            // which no longer borrows a `.snapshotting` status to represent a
            // snapshot, is untouched.
            #expect(try await VolumeSnapshot.query(on: app.db).count() == 0)
            let reloaded = try #require(try await Volume.find(volume.id, on: app.db))
            #expect(reloaded.status == .available)
        }
    }

    /// The volume is read before the transaction that inserts the snapshot. An
    /// attach or a delete accepted in between must win.
    @Test("A volume that changes while its snapshot is admitted is refused", arguments: [true, false])
    func changeDuringAdmissionIsRefused(attaching: Bool) async throws {
        try await withVolume(status: .available) { app, volume, token in
            let volumeID = try volume.requireID()
            let builder = TestDataBuilder(db: app.db)
            let agentID = try await builder.registerAgent(
                on: app, named: "snapshot-race-host",
                hypervisors: [
                    HypervisorSupport(type: .qemu, available: true, accelerated: true, supportsSnapshots: true)
                ])
            try await VolumeReplica.query(on: app.db).filter(\.$volume.$id == volumeID).delete()
            _ = try await placeVolume(volume, on: agentID, using: app.db)
            let project = try #require(try await Project.find(volume.$project.id, on: app.db))
            let vmID = try await builder.createVM(name: "race-vm", project: project).requireID()

            let response = try await app.db.transaction { tx in
                let sql = try #require(tx as? any SQLDatabase)
                try await sql.raw("SELECT id FROM volumes WHERE id = \(bind: volumeID) FOR UPDATE").run()
                let request = Task {
                    var answer: (HTTPStatus, String)?
                    try await app.test(.POST, "/api/volumes/\(volumeID)/snapshot") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        try req.content.encode(self.snapshotBody())
                    } afterResponse: { res in
                        answer = (res.status, res.body.string)
                    }
                    return answer
                }
                // An admission that doesn't take the row lock never waits here.
                for _ in 0..<500 {
                    let waiting = try await sql.raw(
                        """
                        SELECT COUNT(*)::int AS count FROM pg_stat_activity
                        WHERE datname = current_database() AND wait_event_type = 'Lock'
                          AND query ILIKE '%FROM "volumes"%FOR UPDATE%'
                        """
                    ).first(decodingColumn: "count", as: Int.self)
                    if waiting == 1 { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                if attaching {
                    try await sql.raw(
                        "UPDATE volumes SET vm_id = \(bind: vmID), device_name = 'disk1' WHERE id = \(bind: volumeID)"
                    ).run()
                } else {
                    try await sql.raw("UPDATE volumes SET desired_status = 'Absent' WHERE id = \(bind: volumeID)").run()
                }
                return request
            }.value

            let (status, body) = try #require(response)
            #expect(status == .conflict)
            #expect(body.contains(attaching ? "detach the volume first" : "is being deleted"))
            #expect(try await VolumeSnapshot.query(on: app.db).count() == 0)
        }
    }
}
