import AppTestSupport
import Crypto
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Copies of volume snapshots in object storage, and volumes made from them
/// (STR-12).
@Suite("Volume Snapshot Export Tests", .serialized, .postgresFixture)
struct VolumeSnapshotExportTests {
    /// A Ceph volume on `exporter`, and `importer`, a host with local storage in
    /// another site. Agents call a server on a real port, because a client
    /// certificate is believed only from the loopback interface.
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let project: Project
        let token: String
        let volume: Volume
        let exporterID: String
        let importerID: String
        let port: Int
        let storeRoot: String

        // MARK: Users

        func call<Body: Content>(
            _ method: HTTPMethod, _ path: String, _ body: Body? = String?.none, token: String? = nil
        ) async throws -> (status: HTTPStatus, body: String) {
            var result: (HTTPStatus, String) = (.internalServerError, "")
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                if let body { try req.content.encode(body) }
            } afterResponse: { response in
                result = (response.status, response.body.string)
            }
            return result
        }

        func path(_ snapshot: VolumeSnapshot) throws -> String {
            "/api/volumes/\(try volume.requireID())/snapshots/\(try snapshot.requireID())"
        }

        func export(_ snapshot: VolumeSnapshot, token: String? = nil) async throws -> HTTPStatus {
            try await call(.POST, "\(path(snapshot))/export", token: token).status
        }

        func snapshot(_ name: String, size: Int64 = 1 << 30, agentID: String? = nil) async throws -> VolumeSnapshot {
            let snapshot = VolumeSnapshot(
                name: name, description: "", volumeID: try volume.requireID(), projectID: try project.requireID(),
                environment: "development", size: size, agentId: agentID ?? exporterID,
                createdByID: try user.requireID())
            snapshot.status = .available
            snapshot.observedGeneration = 1
            try await snapshot.save(on: app.db)
            return snapshot
        }

        func createVolume(
            _ name: String, from snapshot: VolumeSnapshot, project: Project? = nil, image: UUID? = nil,
            token: String? = nil
        ) async throws -> (status: HTTPStatus, volume: Volume?) {
            let request = CreateVolumeRequest(
                name: name, description: nil, projectId: try (project ?? self.project).requireID(), environment: nil,
                sizeGB: 1, format: nil, volumeType: nil, sourceImageId: image, iopsTotal: nil, bpsTotal: nil,
                sourceSnapshotId: try snapshot.requireID())
            let status = try await call(.POST, "/api/volumes", request, token: token).status
            return (status, try await Volume.query(on: app.db).filter(\.$name == name).first())
        }

        // MARK: Agents

        func agent(
            _ name: String, _ method: HTTPMethod, _ path: String, _ body: Data? = nil
        ) async throws -> (status: HTTPStatus, body: Data) {
            let response = try await app.client.send(
                method, headers: ["X-Forwarded-Client-Cert": "URI=spiffe://strato.local/agent/\(name)"],
                to: URI(string: "http://127.0.0.1:\(port)\(path)")
            ) { req in
                if let body { req.body = ByteBuffer(data: body) }
            }
            return (response.status, response.body.map { Data($0.readableBytesView) } ?? Data())
        }

        func upload(
            _ snapshot: VolumeSnapshot, attempt: UUID, _ number: Int, _ bytes: Data, as name: String = "exporter"
        ) async throws -> HTTPStatus {
            try await agent(
                name, .PUT,
                VolumeSnapshotExportRoutes.part(
                    snapshotID: snapshot.requireID().uuidString, attemptID: attempt, number: number), bytes
            ).status
        }

        func complete(
            _ snapshot: VolumeSnapshot, attempt: UUID, partCount: Int, incremental: Bool
        ) async throws -> HTTPStatus {
            try await agent(
                "exporter", .PUT,
                VolumeSnapshotExportRoutes.attempt(snapshotID: snapshot.requireID().uuidString, attemptID: attempt),
                WireProtocol.makeEncoder().encode(
                    ExportedSnapshotAttempt(partCount: partCount, incremental: incremental))
            ).status
        }

        /// Asks for an export and does what the agent would do.
        func exported(_ name: String, _ parts: [String], incremental: Bool = false) async throws -> VolumeSnapshot {
            let snapshot = try await snapshot(name)
            #expect(try await export(snapshot) == .accepted)
            let attempt = UUID()
            for (number, part) in parts.enumerated() {
                #expect(try await upload(snapshot, attempt: attempt, number, Data(part.utf8)) == .noContent)
            }
            #expect(
                try await complete(
                    snapshot, attempt: attempt, partCount: parts.count, incremental: incremental) == .noContent)
            return snapshot
        }

        func desired(_ snapshot: VolumeSnapshot) async throws -> DesiredSnapshotState {
            let id = try snapshot.requireID().uuidString
            return try #require(
                try await app.desiredStateAssembler.assemble(agentId: exporterID)
                    .snapshots.values.first { $0.snapshotID == id })
        }

        func stored(_ snapshot: VolumeSnapshot) async throws -> VolumeSnapshot {
            try #require(await VolumeSnapshot.find(snapshot.requireID(), on: app.db))
        }

        func reportImported(_ volume: Volume) async throws {
            let resources = AgentResources(
                totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: 1 << 40)
            let state = ObservedVolumeState(
                volumeId: try volume.requireID(), present: true,
                attachment: .file(path: "/volumes/copy.qcow2", format: .qcow2), observedGeneration: 1)
            _ = try await app.observedStateApplier.apply(
                ObservedStateReport(agentId: importerID, vms: [], resources: resources, volumes: [state]))
        }

        func storedFiles() throws -> Int {
            let files = FileManager.default.enumerator(atPath: storeRoot)
            return (files?.allObjects as? [String] ?? []).count {
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: "\(storeRoot)/\($0)", isDirectory: &isDirectory)
                return !isDirectory.boolValue
            }
        }

        func usedStorage() async throws -> Int64 {
            try await QuotaUsageAggregator.infrastructureTotals(
                in: QuotaScope(projects: .project(try project.requireID()), environment: "development"), on: app.db
            ).storageBytes
        }
    }

    private func withFixture(
        capabilities: [String] = [AgentProtocolCompatibility.volumeSnapshotExport],
        _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            app.secretsEncryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
            let storeRoot = NSTemporaryDirectory() + "volume-exports-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }
            app.spireService = SPIREService(
                config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
                logger: app.logger, httpClient: app.client)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "exporter", email: "exporter@example.com", isSystemAdmin: true)
            let organization = try await builder.createOrganization(name: "Export Org")
            let project = try await builder.createProject(
                name: "Export Project", description: "", organization: organization)
            let siteID = try await builder.placementSite(for: project).requireID()
            let checkedAt = Date()
            let exporterID = try await builder.registerAgent(
                on: app, named: "exporter", protocolCapabilities: capabilities,
                dependencyObservations: [
                    NodeDependencyObservation(
                        id: .cephClient, role: .storage, desiredState: .required, ownership: .observeOnly,
                        supervisorState: .notApplicable, compatibility: .compatible, functionalState: .healthy,
                        checkedAt: checkedAt, lastHealthyAt: checkedAt, affectedCapabilities: [.cephVolumes])
                ], siteID: siteID)
            let importerID = try await builder.registerAgent(
                on: app, named: "importer", protocolCapabilities: capabilities)

            func secret(_ purpose: StoredSecretPurpose) async throws -> UUID {
                let secret = StoredSecret(
                    purpose: purpose, encryptedValue: try app.secretsEncryption.encrypt("[client.x]\nkey = k\n"))
                try await secret.create(on: app.db)
                return try secret.requireID()
            }
            let cluster = CephCluster(
                siteID: siteID, fsid: UUID().uuidString.lowercased(), monEndpoints: ["v2:mon:3300"],
                clientName: "client.observer", keyringSecretRef: try await secret(.cephClusterObserverKeyring))
            try await cluster.create(on: app.db)
            let access = CephProjectAccess(
                clusterID: try cluster.requireID(), projectID: try project.requireID(), clientName: "client.x",
                keyringSecretRef: try await secret(.cephProjectKeyring))
            try await access.create(on: app.db)
            let pool = StoragePool(
                name: "shared", mode: .ceph, backing: .filesystem, siteID: siteID,
                cephClusterID: try cluster.requireID(), cephProjectAccessID: try access.requireID(),
                cephPoolName: "rbd", cephNamespace: "x")
            try await pool.create(on: app.db)
            let volume = try await builder.createVolume(
                name: "data", project: project, format: .raw, volumeType: .data, status: .available, generation: 1,
                observedGeneration: 1, poolID: try pool.requireID(), createdBy: user)
            volume.size = 1 << 30
            volume.environment = "development"
            volume.reconcilerAgentId = exporterID
            try await volume.save(on: app.db)

            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let outcome: Result<Void, any Error>
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                try await test(
                    Fixture(
                        app: app, builder: builder, user: user, project: project,
                        token: try await user.generateAPIKey(on: app.db), volume: volume, exporterID: exporterID,
                        importerID: importerID, port: port, storeRoot: storeRoot))
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await app.server.shutdown()
            try outcome.get()
        }
    }

    @Test("An export is complete when the control plane has every file of one attempt")
    func exportConverges() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await !fixture.desired(snapshot).hasExport)
            let unexported = try await fixture.usedStorage()

            #expect(try await fixture.export(snapshot) == .accepted)
            let desired = try await fixture.desired(snapshot)
            #expect(desired.export.hasVolume)
            #expect(!desired.export.volume.hasBaseSnapshotID)
            // The size is not known yet, so the whole volume is reserved for it.
            #expect(try await fixture.usedStorage() == unexported + 1 << 30)

            let attempt = UUID()
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, Data("one".utf8)) == .noContent)
            #expect(
                try await fixture.complete(snapshot, attempt: attempt, partCount: 2, incremental: false) == .conflict)
            // It has no base, so nothing can be a difference to one.
            #expect(
                try await fixture.complete(snapshot, attempt: attempt, partCount: 1, incremental: true) == .conflict)
            #expect(try await fixture.stored(snapshot).exportedAt == nil)
            #expect(try await !fixture.stored(snapshot).desiredSatisfied)

            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, Data("two".utf8)) == .noContent)
            for _ in 0..<2 {
                // The agent repeats a request whose answer it did not hear.
                #expect(
                    try await fixture.complete(snapshot, attempt: attempt, partCount: 2, incremental: false)
                        == .noContent)
            }
            #expect(try await fixture.stored(snapshot).desiredSatisfied)
            #expect(try await !fixture.desired(snapshot).hasExport)
            #expect(try await fixture.usedStorage() == unexported + 6)
            #expect(try fixture.storedFiles() == 2)

            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, Data("late".utf8)) == .notFound)
            #expect(try fixture.storedFiles() == 2)
        }
    }

    @Test("A new attempt replaces the files of one that was cut short")
    func attemptsReplaceEachOther() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await fixture.upload(snapshot, attempt: UUID(), 0, Data("early".utf8)) == .notFound)
            #expect(try await fixture.export(snapshot) == .accepted)
            let cutShort = UUID()
            for number in 0..<3 {
                #expect(try await fixture.upload(snapshot, attempt: cutShort, number, Data("x".utf8)) == .noContent)
            }
            let attempt = UUID()
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, Data("a".utf8)) == .noContent)
            #expect(try fixture.storedFiles() == 1)
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, Data("b".utf8)) == .noContent)
            // The first attempt's last upload was still on its way.
            #expect(try await fixture.upload(snapshot, attempt: cutShort, 3, Data("x".utf8)) == .conflict)
            #expect(
                try await fixture.complete(snapshot, attempt: attempt, partCount: 1, incremental: false) == .noContent)

            #expect(try fixture.storedFiles() == 1)
            let copy = try await fixture.createVolume("copy", from: snapshot)
            let id = try #require(copy.volume?.requireID().uuidString)
            let file = try await fixture.agent(
                "importer", .GET, VolumeSnapshotExportRoutes.sourcePart(volumeID: id, number: 0))
            #expect(file.body == Data("b".utf8))
        }
    }

    @Test("A volume is made from a snapshot's changes and everything they are based on")
    func volumeFromIncrementalExport() async throws {
        try await withFixture { fixture in
            let first = try await fixture.exported("first", ["one", "two"])
            let second = try await fixture.snapshot("second")
            #expect(try await fixture.export(second) == .accepted)
            #expect(
                try await fixture.desired(second).export.volume.baseSnapshotID == (try first.requireID().uuidString))
            let attempt = UUID()
            #expect(try await fixture.upload(second, attempt: attempt, 0, Data("three".utf8)) == .noContent)
            #expect(
                try await fixture.complete(second, attempt: attempt, partCount: 1, incremental: true) == .noContent)

            let (status, created) = try await fixture.createVolume("copy", from: second)
            #expect(status == .accepted)
            let volume = try #require(created)
            let id = try volume.requireID().uuidString
            let desired = try #require(
                await fixture.app.desiredStateAssembler.assemble(agentId: fixture.importerID).volumes.values.first)
            #expect(desired.source.kind == DesiredVolumeSource.clone)
            #expect(desired.source.snapshotExportID == volume.sourceExportID?.uuidString)

            let answer = try await fixture.agent("importer", .GET, VolumeSnapshotExportRoutes.source(volumeID: id))
            let manifest = try WireProtocol.makeDecoder().decode(ExportedSnapshotManifest.self, from: answer.body)
            #expect(manifest.volumeSizeBytes == 1 << 30)
            let expected = ["one", "two", "three"].map { Data($0.utf8) }
            #expect(manifest.parts.map(\.sizeBytes) == expected.map { Int64($0.count) })
            for (number, bytes) in expected.enumerated() {
                let path = VolumeSnapshotExportRoutes.sourcePart(volumeID: id, number: number)
                #expect(try await fixture.agent("importer", .GET, path).body == bytes)
                #expect(
                    manifest.parts[number].sha256
                        == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
                // Another host has no business with it.
                #expect(try await fixture.agent("exporter", .GET, path).status == .notFound)
            }

            try await fixture.reportImported(volume)
            let finished = try #require(await Volume.find(volume.requireID(), on: fixture.app.db))
            #expect(finished.sourceExportID == nil)
            #expect(finished.sourceSnapshotID == (try second.requireID()))
            #expect(
                try await fixture.agent("importer", .GET, VolumeSnapshotExportRoutes.source(volumeID: id)).status
                    == .notFound)
            // If the host loses the volume, it must not start over with an empty one.
            let later = try #require(
                await fixture.app.desiredStateAssembler.assemble(agentId: fixture.importerID).volumes.values.first)
            #expect(later.source.kind == DesiredVolumeSource.clone)
            #expect(!later.source.hasSnapshotExportID)
        }
    }

    @Test("An export that the agent wrote whole does not depend on its base")
    func wholeExportDropsItsBase() async throws {
        try await withFixture { fixture in
            let first = try await fixture.exported("first", ["one"])
            let second = try await fixture.exported("second", ["whole"], incremental: false)
            #expect(try await fixture.call(.DELETE, fixture.path(first)).status == .accepted)
            try await fixture.stored(first).delete(on: fixture.app.db)
            #expect(await VolumeSnapshotExportService.sweep(app: fixture.app) == 1)
            #expect(try fixture.storedFiles() == 1)
            #expect(try await fixture.createVolume("copy", from: second).status == .accepted)
        }
    }

    @Test("The files of a deleted snapshot stay as long as something needs them")
    func filesOutliveTheirSnapshot() async throws {
        try await withFixture { fixture in
            let first = try await fixture.exported("first", ["one"])
            let second = try await fixture.exported("second", ["two"], incremental: true)
            let volume = try #require(try await fixture.createVolume("copy", from: second).volume)
            for snapshot in [first, second] { try await fixture.stored(snapshot).delete(on: fixture.app.db) }

            #expect(await VolumeSnapshotExportService.sweep(app: fixture.app) == 0)
            #expect(try fixture.storedFiles() == 2)
            #expect(try await fixture.usedStorage() >= 6)

            try await fixture.reportImported(volume)
            #expect(await VolumeSnapshotExportService.sweep(app: fixture.app) == 2)
            #expect(try fixture.storedFiles() == 0)
        }
    }

    @Test("Deleting a snapshot ends its running export")
    func deletionStopsTheExport() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await fixture.export(snapshot) == .accepted)
            let attempt = UUID()
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, Data("one".utf8)) == .noContent)
            #expect(try await fixture.call(.DELETE, fixture.path(snapshot)).status == .accepted)
            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, Data("two".utf8)) == .notFound)
            #expect(
                try await fixture.complete(snapshot, attempt: attempt, partCount: 1, incremental: false) == .notFound)
            #expect(try fixture.storedFiles() == 1)
            #expect(try await fixture.export(snapshot) == .conflict)
        }
    }

    @Test("Only the snapshot's own agent can upload, and no more than the volume can hold")
    func uploadsAreLimited() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first", size: 1 << 20)
            #expect(try await fixture.export(snapshot) == .accepted)
            let attempt = UUID()
            #expect(
                try await fixture.upload(snapshot, attempt: attempt, 0, Data("x".utf8), as: "importer") == .notFound)
            #expect(
                try await fixture.upload(snapshot, attempt: attempt, 0, Data("x".utf8), as: "stranger") == .forbidden)
            let half = Data(count: 10 << 20)
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, half) == .noContent)
            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, half) == .payloadTooLarge)
            #expect(try fixture.storedFiles() == 1)

            let path = VolumeSnapshotExportRoutes.part(
                snapshotID: try snapshot.requireID().uuidString, attemptID: attempt, number: 1)
            #expect(try await fixture.call(.PUT, path).status == .unauthorized)
        }
    }

    @Test("An agent can't pile up files, whichever attempts and numbers it uses")
    func filesDoNotPileUp() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first", size: 1 << 20)
            #expect(try await fixture.export(snapshot) == .accepted)
            let bytes = Data(count: 1 << 20)
            for _ in 0..<3 {
                #expect(try await fixture.upload(snapshot, attempt: UUID(), 1, bytes) == .conflict)
            }
            #expect(try fixture.storedFiles() == 0)
            for _ in 0..<3 {
                #expect(try await fixture.upload(snapshot, attempt: UUID(), 0, bytes) == .noContent)
                #expect(try fixture.storedFiles() == 1)
            }

            let attempt = UUID()
            let limit = VolumeSnapshotExportService.maximumPartCount(volumeSize: 1 << 20)
            for number in 0..<limit {
                #expect(try await fixture.upload(snapshot, attempt: attempt, number, bytes) == .noContent)
            }
            #expect(try await fixture.upload(snapshot, attempt: attempt, limit, bytes) == .payloadTooLarge)
            #expect(try fixture.storedFiles() == limit)

            // Going back to an earlier file drops those after it.
            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, bytes) == .noContent)
            #expect(try fixture.storedFiles() == 1)

            let id = try snapshot.requireID()
            #expect(fixture.app.volumeSnapshotUploads.begin(id))
            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, bytes) == .serviceUnavailable)
            fixture.app.volumeSnapshotUploads.end(id)
            #expect(try await fixture.upload(snapshot, attempt: attempt, 1, bytes) == .noContent)
        }
    }

    @Test("A file that was stored but never recorded is deleted later")
    func unrecordedFileIsDeleted() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await fixture.export(snapshot) == .accepted)
            let (id, attempt) = (try snapshot.requireID(), UUID())
            // The control plane stops after it has stored the file.
            let admitted = try #require(
                await VolumeSnapshotExportService.admitPart(
                    0, attemptID: attempt, snapshotID: id, agentID: fixture.exporterID, on: fixture.app.db))
            let writer = try await fixture.app.imageObjectStore.openWriter(key: admitted.cleanup.key)
            try await writer.write(ByteBuffer(string: "lost"))
            try await writer.finish()

            #expect(try await fixture.upload(snapshot, attempt: attempt, 0, Data("kept".utf8)) == .noContent)
            #expect(await ImageObjectCleanup.sweep(app: fixture.app) == 0)
            #expect(try fixture.storedFiles() == 2)
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            try await sql.raw("UPDATE image_object_deletions SET next_attempt_at = now()").run()
            // Too late to record it: it may be gone already.
            await #expect(throws: Abort.self) {
                _ = try await VolumeSnapshotExportService.record(
                    .init(
                        attemptID: attempt, number: 0, objectID: admitted.objectID, cleanup: admitted.cleanup,
                        sizeBytes: 4, sha256: ""),
                    snapshotID: id, agentID: fixture.exporterID, on: fixture.app.db)
            }
            #expect(await ImageObjectCleanup.sweep(app: fixture.app) == 1)
            #expect(try fixture.storedFiles() == 1)
            #expect(
                try await fixture.complete(snapshot, attempt: attempt, partCount: 1, incremental: false) == .noContent)
        }
    }

    @Test("A chain of incremental exports ends after a while")
    func chainsAreBounded() async throws {
        try await withFixture { fixture in
            var previous = try await fixture.exported("0", ["whole"])
            for number in 1..<VolumeSnapshotExportService.maximumChainLength {
                previous = try await fixture.exported("\(number)", ["change"], incremental: true)
            }
            let next = try await fixture.snapshot("next")
            #expect(try await fixture.export(next) == .accepted)
            #expect(try await !fixture.desired(next).export.volume.hasBaseSnapshotID)
            _ = previous
        }
    }

    @Test("A volume can be made only from a complete export that the user may copy")
    func createIsRefused() async throws {
        try await withFixture { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await fixture.createVolume("a", from: snapshot).status == .conflict)
            #expect(try await fixture.export(snapshot) == .accepted)
            #expect(try await fixture.createVolume("b", from: snapshot).status == .conflict)

            let exported = try await fixture.exported("second", ["one"])
            #expect(try await fixture.createVolume("c", from: exported, image: UUID()).status != .accepted)
            let other = try await fixture.builder.createProject(
                name: "Other", description: "", organization: fixture.project.$organization.get(on: fixture.app.db))
            #expect(try await fixture.createVolume("d", from: exported, project: other).status == .notFound)

            // Someone who can create volumes in the project, but not copy this one.
            let viewer = try await fixture.builder.createUser(username: "viewer", email: "viewer@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: try viewer.requireID(), role: .viewer, nodeType: .project,
                nodeID: try fixture.project.requireID(), createdBy: try fixture.user.requireID(), on: fixture.app.db)
            let token = try await viewer.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.export(snapshot, token: token) == .forbidden)
            #expect(try await fixture.createVolume("e", from: exported, token: token).status == .forbidden)
            #expect(try await Volume.query(on: fixture.app.db).count() == 1)
        }
    }

    @Test("Older agents are not asked to export or to read an export")
    func olderAgents() async throws {
        try await withFixture(capabilities: []) { fixture in
            let snapshot = try await fixture.snapshot("first")
            #expect(try await fixture.export(snapshot) == .conflict)
            #expect(try await fixture.stored(snapshot).exportDesired == false)
        }
    }
}
