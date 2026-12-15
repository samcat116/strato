import Fluent
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Regression tests for image storage durability:
///
/// - STR-367 (#1499): URL imports survive process loss. Work is owned by a
///   database lease, abandoned work is reclaimed by any replica, and retries
///   are bounded.
/// - STR-368 (#1500): a superseded fetch can never overwrite or orphan the
///   current artifact's bytes. Every write has its own key, and publication is
///   fenced by the lease.
/// - STR-369 (#1501): deletion intent is durable until the object store
///   confirms the delete.
///
/// Fault injection goes through `FaultInjectingImageObjectStore`, which can
/// hold a writer before its first write or before it publishes, and can make
/// deletes fail. The fetches are real: a local origin serves the bytes.
@Suite("Image Storage Durability Tests", .serialized, .postgresFixture)
struct ImageStorageDurabilityTests {

    // MARK: - Fixture

    /// Minimal qcow2 header with a 10 GiB guest-visible virtual size.
    static func qcow2Bytes(marker: UInt8 = 0) -> [UInt8] {
        var bytes: [UInt8] = [0x51, 0x46, 0x49, 0xFB]
        bytes.append(contentsOf: [UInt8](repeating: 0x00, count: 20))
        let virtualSize: UInt64 = 10 * 1024 * 1024 * 1024
        bytes.append(
            contentsOf: (0..<MemoryLayout<UInt64>.size).reversed().map {
                UInt8(truncatingIfNeeded: virtualSize >> UInt64($0 * 8))
            })
        bytes.append(contentsOf: [UInt8](repeating: 0x00, count: 480))
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        bytes.append(marker)
        return bytes
    }

    static func sha256(_ bytes: [UInt8]) -> String {
        ImageValidationService.computeChecksum(from: ByteBuffer(bytes: bytes))
    }

    struct Fixture: Sendable {
        let app: Application
        let store: FaultInjectingImageObjectStore
        let rootPath: String
        let originPort: Int
        let projectID: UUID
        let userID: UUID
        let authToken: String

        var sourceURL: String { "http://127.0.0.1:\(originPort)/image.qcow2" }

        func path(of key: String) -> String { "\(rootPath)/\(key)" }

        func bytes(at key: String) -> [UInt8]? {
            FileManager.default.contents(atPath: path(of: key)).map { [UInt8]($0) }
        }

        func writeObject(_ bytes: [UInt8], at key: String) async throws {
            let writer = try await store.base.openWriter(key: key)
            try await writer.write(ByteBuffer(bytes: bytes))
            try await writer.finish()
        }

        func makeImage(name: String = "durable") async throws -> UUID {
            let image = Image(
                name: name, description: "", projectID: projectID, architecture: .x86_64,
                status: .pending, uploadedByID: userID)
            try await image.save(on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: userID, role: .admin,
                nodeType: .image, nodeID: try image.requireID(), createdBy: userID, on: app.db)
            return try image.requireID()
        }

        /// A pending URL import as the create endpoints write it, without the
        /// in-process dispatch: what a crash right after commit leaves behind.
        func makePendingImport(
            imageID: UUID, kind: ArtifactKind = .diskImage, sourceURL: String? = nil
        ) async throws -> ImageArtifact {
            let artifactID = UUID()
            let artifact = ImageArtifact(
                id: artifactID, imageID: imageID, kind: kind, format: nil, architecture: .x86_64,
                filename: "image.qcow2", size: 0, checksum: "",
                storagePath: ImageObjectKey.artifact(
                    projectId: projectID, imageId: imageID, kind: kind.protocolValue,
                    objectId: artifactID, filename: "image.qcow2"),
                status: .pending, sourceURL: sourceURL ?? self.sourceURL)
            try await artifact.save(on: app.db)
            return artifact
        }

        func sql() throws -> any SQLDatabase {
            try #require(app.db as? any SQLDatabase)
        }

        func artifact(_ id: UUID) async throws -> ImageArtifact? {
            try await ImageArtifact.find(id, on: app.db)
        }

        /// Ends a lease as if its holder vanished, without waiting it out.
        func expireLease(_ id: UUID) async throws {
            try await sql().raw(
                """
                UPDATE image_artifacts
                SET fetch_lease_expires_at = now() - interval '1 second'
                WHERE id = \(bind: id)
                """
            ).run()
        }

        /// Ages an unclaimed import past the recovery grace period.
        func ageUnclaimed(_ id: UUID) async throws {
            try await sql().raw(
                """
                UPDATE image_artifacts
                SET updated_at = now() - interval '10 minutes'
                WHERE id = \(bind: id)
                """
            ).run()
        }

        /// Makes every recorded cleanup due now, skipping backoff and lease waits.
        func makeCleanupDue() async throws {
            try await sql().raw(
                "UPDATE image_object_deletions SET next_attempt_at = now() - interval '1 second'"
            ).run()
        }

        func waitForArtifact(
            _ id: UUID, timeout: Duration = .seconds(15),
            until predicate: @Sendable (ImageArtifact?) -> Bool
        ) async throws -> ImageArtifact? {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                let artifact = try await self.artifact(id)
                if predicate(artifact) { return artifact }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Artifact \(id) did not reach the expected state")
            return try await self.artifact(id)
        }

        func waitUntil(
            timeout: Duration = .seconds(15), _ condition: @Sendable () async throws -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Condition was not met in time")
        }
    }

    /// A bare Vapor app serving the image bytes. Not the control plane: its
    /// routes would sit behind auth.
    private static func makeOrigin() async throws -> (Application, Int) {
        var env = Environment.testing
        env.arguments = ["vapor"]
        let origin = try await Application.make(env)
        origin.logger.logLevel = .error
        let payload = qcow2Bytes()
        origin.get("image.qcow2") { _ -> Response in
            Response(
                status: .ok,
                headers: ["Content-Type": "application/octet-stream"],
                body: .init(buffer: ByteBuffer(bytes: payload)))
        }
        try await origin.server.start(address: .hostname("127.0.0.1", port: 0))
        guard let port = origin.http.server.shared.localAddress?.port else {
            await origin.server.shutdown()
            try await origin.asyncShutdown()
            throw ImageError.downloadFailed("origin server did not report a bound port")
        }
        return (origin, port)
    }

    /// Fast lease timing so renewal and expiry happen inside a test.
    static let fastTiming = ImageImportLease.Timing(
        leaseSeconds: 120, renewIntervalSeconds: 0.2, publishMarginSeconds: 30)

    private func withFixture(
        fetchService: ((Application) -> any ImageFetchServiceProtocol)? = nil,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        let (origin, port) = try await Self.makeOrigin()
        let app = try await Application.makeForTesting()
        let root = NSTemporaryDirectory().appending("strato-durability-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        func teardown() async {
            await origin.server.shutdown()
            try? await origin.asyncShutdown()
            try? await app.shutdownForTesting()
            try? FileManager.default.removeItem(atPath: root)
        }

        do {
            try await configure(app)
            let store = FaultInjectingImageObjectStore(base: FilesystemImageObjectStore(rootPath: root))
            app.imageObjectStore = store
            app.imageFetchService =
                fetchService?(app) ?? ImageFetchService(app: app, timing: Self.fastTiming)

            let builder = TestDataBuilder(db: app.db)
            let suffix = UUID().uuidString.prefix(8)
            let user = try await builder.createUser(
                username: "durable-\(suffix)", email: "durable-\(suffix)@example.com")
            let org = try await builder.createOrganization(name: "Durable \(suffix)")
            try await RoleBindingService.grant(
                principalType: .user, principalID: try user.requireID(), role: .admin,
                nodeType: .organization, nodeID: try org.requireID(), createdBy: nil, on: app.db)
            let project = try await builder.createProject(
                name: "Durable \(suffix)", description: "", organization: org)
            let token = try await user.generateAPIKey(on: app.db)

            try await body(
                Fixture(
                    app: app, store: store, rootPath: root, originPort: port,
                    projectID: try project.requireID(), userID: try user.requireID(),
                    authToken: token))
        } catch {
            await teardown()
            throw error
        }
        await teardown()
    }

    // MARK: - STR-367: recovery of interrupted imports

    @Test("Only one of several concurrent claims on an import wins, across replicas")
    func concurrentClaimsAreExclusive() async throws {
        try await withFixture { f in
            let databaseName = try #require(f.app.storage[TestDatabaseNameKey.self])
            let replica = try await Application.makeForTesting(database: databaseName, owningDatabase: false)
            do {
                let imageID = try await f.makeImage()
                let artifact = try await f.makePendingImport(imageID: imageID)
                let artifactID = try artifact.requireID()
                let replicaDB = replica.db
                let primaryDB = f.app.db

                let winners = try await withThrowingTaskGroup(of: Bool.self) { group in
                    for index in 0..<8 {
                        let db = index.isMultiple(of: 2) ? primaryDB : replicaDB
                        group.addTask {
                            try await ImageImportLease.claim(
                                artifactID: artifactID, token: UUID(), timing: .standard, on: db) != nil
                        }
                    }
                    return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
                }
                #expect(winners == 1)
                let claimed = try #require(try await f.artifact(artifactID))
                #expect(claimed.status == .downloading)
                #expect(claimed.fetchAttempts == 1)
                #expect(claimed.fetchLeaseToken != nil)
            } catch {
                try? await replica.asyncShutdown()
                throw error
            }
            try? await replica.asyncShutdown()
        }
    }

    @Test("Both replicas dispatching the same import download it once")
    func duplicateDispatchAcrossReplicasDownloadsOnce() async throws {
        try await withFixture { f in
            let databaseName = try #require(f.app.storage[TestDatabaseNameKey.self])
            let replica = try await Application.makeForTesting(database: databaseName, owningDatabase: false)
            do {
                try await configure(replica)
                replica.imageObjectStore = f.store
                replica.imageFetchService = ImageFetchService(app: replica, timing: Self.fastTiming)

                let imageID = try await f.makeImage()
                let artifactID = try await f.makePendingImport(imageID: imageID).requireID()
                async let first: Void = f.app.imageFetchService.startArtifactFetch(artifactId: artifactID)
                async let second: Void = replica.imageFetchService.startArtifactFetch(artifactId: artifactID)
                _ = try await (first, second)

                let ready = try await f.waitForArtifact(artifactID) { $0?.status == .ready }
                #expect(ready?.fetchAttempts == 1)
                #expect(ready?.checksum == Self.sha256(Self.qcow2Bytes()))
                #expect(f.store.finishedKeys.count == 1)
            } catch {
                try? await replica.asyncShutdown()
                throw error
            }
            try? await replica.asyncShutdown()
        }
    }

    @Test("A pending import whose process died before dispatch is resumed after restart")
    func pendingImportOrphanedBeforeDispatchIsResumed() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let artifactID = try await f.makePendingImport(imageID: imageID).requireID()

            // A freshly created import is left to the request that made it.
            let early = await ImageImportLease.recoverAbandoned(app: f.app)
            #expect(early.resumed == 0)
            #expect(try await f.artifact(artifactID)?.status == .pending)

            // Past the grace period, the "restarted" control plane — which has
            // no memory of the original request — picks it up.
            try await f.ageUnclaimed(artifactID)
            let recovered = await ImageImportLease.recoverAbandoned(app: f.app)
            #expect(recovered.resumed == 1)

            let ready = try await f.waitForArtifact(artifactID) { $0?.status == .ready }
            #expect(ready?.checksum == Self.sha256(Self.qcow2Bytes()))
            #expect(ready?.fetchLeaseToken == nil)
            // The image's status is recomputed just after the artifact's.
            let db = f.app.db
            try await f.waitUntil { try await Image.find(imageID, on: db)?.status == .ready }
        }
    }

    @Test("A download whose worker died is reclaimed only after its lease lapses")
    func interruptedDownloadIsReclaimedAfterLeaseLapses() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let artifactID = try await f.makePendingImport(imageID: imageID).requireID()

            // A worker claims and then vanishes mid-transfer.
            let dead = try #require(
                try await ImageImportLease.claim(
                    artifactID: artifactID, token: UUID(), timing: .standard, on: f.app.db))

            // While its lease stands, nobody else may take the import.
            #expect(await ImageImportLease.recoverAbandoned(app: f.app).resumed == 0)
            #expect(try await f.artifact(artifactID)?.status == .downloading)

            try await f.expireLease(artifactID)
            #expect(await ImageImportLease.recoverAbandoned(app: f.app).resumed == 1)

            let ready = try await f.waitForArtifact(artifactID) { $0?.status == .ready }
            #expect(ready?.fetchAttempts == 2)
            // The retry wrote somewhere the dead worker never could.
            #expect(ready?.storagePath != dead.storagePath)
            #expect(f.bytes(at: try #require(ready?.storagePath)) == Self.qcow2Bytes())
        }
    }

    @Test("Bytes published before the ready save are re-fetched, verified, and the stray object collected")
    func objectCommittedBeforeMetadataSaveIsReconciled() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let artifactID = try await f.makePendingImport(imageID: imageID).requireID()

            // The worker published its object and died before saving `.ready`.
            let dead = try #require(
                try await ImageImportLease.claim(
                    artifactID: artifactID, token: UUID(), timing: .standard, on: f.app.db))
            let strayBytes: [UInt8] = Array("not what the row will describe".utf8)
            try await f.writeObject(strayBytes, at: dead.storagePath)
            try await f.expireLease(artifactID)

            #expect(await ImageImportLease.recoverAbandoned(app: f.app).resumed == 1)
            let ready = try #require(try await f.waitForArtifact(artifactID) { $0?.status == .ready })

            // Ready describes bytes that were validated and hashed by the retry.
            #expect(ready.checksum == Self.sha256(Self.qcow2Bytes()))
            #expect(f.bytes(at: ready.storagePath) == Self.qcow2Bytes())

            // The stray object is scheduled for collection and goes once due.
            let intents = try await ImageObjectDeletion.query(on: f.app.db).all()
            #expect(intents.map(\.objectKey) == [dead.storagePath])
            try await f.makeCleanupDue()
            #expect(await ImageObjectCleanup.sweep(app: f.app) == 1)
            #expect(f.bytes(at: dead.storagePath) == nil)
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)
        }
    }

    @Test("An import interrupted too many times fails with a usable error")
    func retryExhaustionFailsTheImport() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let artifactID = try await f.makePendingImport(imageID: imageID).requireID()
            for _ in 0..<ImageImportLease.maxAttempts {
                _ = try #require(
                    try await ImageImportLease.claim(
                        artifactID: artifactID, token: UUID(), timing: .standard, on: f.app.db))
                try await f.expireLease(artifactID)
            }
            // No further claim is possible...
            #expect(
                try await ImageImportLease.claim(
                    artifactID: artifactID, token: UUID(), timing: .standard, on: f.app.db) == nil)

            // ...and the sweep turns the stuck row into a terminal error.
            let outcome = await ImageImportLease.recoverAbandoned(app: f.app)
            #expect(outcome.abandoned == 1)
            #expect(outcome.resumed == 0)
            let failed = try #require(try await f.artifact(artifactID))
            #expect(failed.status == .error)
            #expect(failed.errorMessage?.contains("interrupted \(ImageImportLease.maxAttempts) times") == true)
            #expect(failed.fetchLeaseToken == nil)
            #expect(try await Image.find(imageID, on: f.app.db)?.status == .error)
        }
    }

    @Test("Empty shells, uploaded artifacts and URL-less rows are never dispatched")
    func recoveryIgnoresNonImports() async throws {
        let mock = MockImageFetchService()
        try await withFixture(fetchService: { _ in mock }) { f in
            _ = try await f.makeImage(name: "empty shell")

            let uploadedImage = try await f.makeImage(name: "uploaded")
            let uploaded = ImageArtifact(
                imageID: uploadedImage, kind: .kernel, format: nil, architecture: .x86_64,
                filename: "vmlinux", size: 3, checksum: Self.sha256([1, 2, 3]),
                storagePath: "\(f.projectID)/\(uploadedImage)/kernel/x/vmlinux")
            try await uploaded.save(on: f.app.db)

            let urlless = try await f.makePendingImport(imageID: try await f.makeImage(name: "urlless"))
            try await f.sql().raw(
                "UPDATE image_artifacts SET source_url = NULL WHERE id = \(bind: try urlless.requireID())"
            ).run()

            for artifact in try await ImageArtifact.query(on: f.app.db).all() {
                try await f.ageUnclaimed(try artifact.requireID())
            }
            let outcome = await ImageImportLease.recoverAbandoned(app: f.app)
            #expect(outcome.resumed == 0)
            #expect(outcome.abandoned == 0)
            #expect(await mock.startedArtifactFetches.isEmpty)
        }
    }

    @Test("A worker that lost its lease can no longer write to the row")
    func staleClaimIsFencedOut() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let artifactID = try await f.makePendingImport(imageID: imageID).requireID()
            let db = f.app.db

            let stale = try #require(
                try await ImageImportLease.claim(artifactID: artifactID, token: UUID(), timing: .standard, on: db))
            try await f.expireLease(artifactID)
            let current = try #require(
                try await ImageImportLease.claim(artifactID: artifactID, token: UUID(), timing: .standard, on: db))

            let checksum = Self.sha256(Self.qcow2Bytes())
            #expect(try await ImageImportLease.renew(stale, timing: .standard, on: db) == false)
            #expect(try await ImageImportLease.recordProgress(stale, progress: 50, on: db) == false)
            #expect(
                try await ImageImportLease.publishReady(
                    stale, size: 1, checksum: checksum, format: .qcow2, virtualSize: 1, on: db) == false)
            #expect(try await ImageImportLease.fail(stale, message: "late", on: db) == false)
            #expect(try await ImageImportLease.release(stale, on: db) == false)
            #expect(try await f.artifact(artifactID)?.status == .downloading)

            #expect(
                try await ImageImportLease.publishReady(
                    current, size: 1, checksum: checksum, format: .qcow2, virtualSize: 1, on: db))
            let ready = try #require(try await f.artifact(artifactID))
            #expect(ready.status == .ready)
            #expect(ready.storagePath == current.storagePath)
        }
    }

    // MARK: - STR-368: fencing superseded fetches

    @Test("A fetch that publishes after its artifact was replaced cannot touch the replacement")
    func replacementWinsOverLatePublication() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let fetchA = try await f.makePendingImport(imageID: imageID)
            let fetchAID = try fetchA.requireID()
            let keyA = fetchA.storagePath

            // A passes its publication fence and is held just before publishing.
            f.store.hold(.finish, keyContaining: fetchAID.uuidString)
            try await f.app.imageFetchService.startArtifactFetch(artifactId: fetchAID)
            try await f.waitUntil { f.store.hasArrived(.finish, keyContaining: fetchAID.uuidString) }

            // B replaces A — same image, same kind, same filename — and completes.
            let bytesB = Self.qcow2Bytes(marker: 0xB)
            let replacementID = UUID()
            let keyB = ImageObjectKey.artifact(
                projectId: f.projectID, imageId: imageID, kind: "disk-image",
                objectId: replacementID, filename: "image.qcow2")
            #expect(keyB != keyA)
            try await f.writeObject(bytesB, at: keyB)
            let artifactB = ImageArtifact(
                id: replacementID, imageID: imageID, kind: .diskImage, format: .qcow2,
                architecture: .x86_64, filename: "image.qcow2", size: Int64(bytesB.count),
                checksum: Self.sha256(bytesB), storagePath: keyB)
            let replacement = try await ImageController.replaceArtifact(
                imageID: imageID, kind: .diskImage, with: artifactB, on: f.app.db)
            #expect(replacement.replacedArtifactID == fetchAID)
            // A's key is collected only after A's lease could have run out.
            let intent = try #require(replacement.cleanup)
            #expect(intent.key == keyA)
            #expect(try await ImageObjectDeletion.find(intent.id, on: f.app.db)!.nextAttemptAt > Date())

            // A resumes and publishes. Its key is its own, and its fenced
            // metadata save matches nothing, so it removes what it wrote.
            f.store.release(.finish)
            try await f.waitUntil {
                f.store.finishedKeys.contains(keyA) && f.bytes(at: keyA) == nil
            }

            let current = try #require(
                try await ImageArtifact.query(on: f.app.db).filter(\.$image.$id == imageID).first())
            #expect(current.id == replacementID)
            #expect(current.status == .ready)
            #expect(f.bytes(at: current.storagePath) == bytesB)
            #expect(Self.sha256(f.bytes(at: current.storagePath) ?? []) == current.checksum)
        }
    }

    @Test("A fetch replaced before it publishes is stopped at its fence")
    func replacementBeforePublicationStopsTheFetch() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let fetchA = try await f.makePendingImport(imageID: imageID)
            let fetchAID = try fetchA.requireID()

            f.store.hold(.write, keyContaining: fetchAID.uuidString)
            try await f.app.imageFetchService.startArtifactFetch(artifactId: fetchAID)
            try await f.waitUntil { f.store.hasArrived(.write, keyContaining: fetchAID.uuidString) }

            // Replace A with another URL import; the replacement's key differs.
            let fetchB = try await ImageController.replaceArtifact(
                imageID: imageID, kind: .diskImage,
                with: ImageArtifact(
                    id: UUID(), imageID: imageID, kind: .diskImage, format: nil, architecture: .x86_64,
                    filename: "image.qcow2", size: 0, checksum: "",
                    storagePath: ImageObjectKey.artifact(
                        projectId: f.projectID, imageId: imageID, kind: "disk-image",
                        objectId: UUID(), filename: "image.qcow2"),
                    status: .pending, sourceURL: f.sourceURL),
                on: f.app.db)
            #expect(fetchB.replacedArtifactID == fetchAID)

            // A's renewal or its pre-publication fence sees the row is gone; A
            // never publishes anything.
            f.store.release(.write)
            try await f.waitUntil { f.store.abortedKeys.contains(fetchA.storagePath) }
            #expect(!f.store.finishedKeys.contains(fetchA.storagePath))
            #expect(f.bytes(at: fetchA.storagePath) == nil)
        }
    }

    @Test("A fetch on another replica that publishes after its artifact was deleted leaves no bytes behind")
    func artifactDeletionWinsOverLatePublication() async throws {
        try await withFixture { f in
            // The fetch runs on a second replica, which the deleting request's
            // local cancel never reaches.
            let databaseName = try #require(f.app.storage[TestDatabaseNameKey.self])
            let replica = try await Application.makeForTesting(database: databaseName, owningDatabase: false)
            do {
                try await configure(replica)
                replica.imageObjectStore = f.store
                replica.imageFetchService = ImageFetchService(app: replica, timing: Self.fastTiming)

                let imageID = try await f.makeImage()
                let fetchA = try await f.makePendingImport(imageID: imageID)
                let fetchAID = try fetchA.requireID()

                // A passes its publication fence and is held just before publishing.
                f.store.hold(.finish, keyContaining: fetchAID.uuidString)
                try await replica.imageFetchService.startArtifactFetch(artifactId: fetchAID)
                try await f.waitUntil { f.store.hasArrived(.finish, keyContaining: fetchAID.uuidString) }

                try await f.app.test(
                    .DELETE, "/api/projects/\(f.projectID)/images/\(imageID)/artifacts/disk-image"
                ) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: f.authToken)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
                #expect(try await f.artifact(fetchAID) == nil)
                // The deletion is held open past A's lease, for a late publication.
                let intent = try #require(try await ImageObjectDeletion.query(on: f.app.db).first())
                #expect(intent.objectKey == fetchA.storagePath)
                #expect(intent.nextAttemptAt > Date())

                // A tries to publish anyway. Either the delete's cleanup already
                // took its staging file (the publish fails and A aborts) or A
                // publishes and its fenced save, matching nothing, removes
                // what it wrote. Both leave nothing behind.
                f.store.release(.finish)
                try await f.waitUntil {
                    (f.store.finishedKeys.contains(fetchA.storagePath)
                        || f.store.abortedKeys.contains(fetchA.storagePath))
                        && f.bytes(at: fetchA.storagePath) == nil
                }

                // And the held-open intent still finishes the job once due.
                try await f.makeCleanupDue()
                #expect(await ImageObjectCleanup.sweep(app: f.app) == 1)
                #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)
            } catch {
                try? await replica.asyncShutdown()
                throw error
            }
            try? await replica.asyncShutdown()
        }
    }

    @Test("Deleting an artifact cancels this process's fetch of it without leaving bytes")
    func artifactDeletionCancelsLocalFetch() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let fetchA = try await f.makePendingImport(imageID: imageID)
            let fetchAID = try fetchA.requireID()

            f.store.hold(.finish, keyContaining: fetchAID.uuidString)
            try await f.app.imageFetchService.startArtifactFetch(artifactId: fetchAID)
            try await f.waitUntil { f.store.hasArrived(.finish, keyContaining: fetchAID.uuidString) }

            try await f.app.test(
                .DELETE, "/api/projects/\(f.projectID)/images/\(imageID)/artifacts/disk-image"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: f.authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            try await f.waitUntil { f.store.abortedKeys.contains(fetchA.storagePath) }
            #expect(!f.store.finishedKeys.contains(fetchA.storagePath))
            #expect(f.bytes(at: fetchA.storagePath) == nil)
            #expect(try await f.artifact(fetchAID) == nil)
        }
    }

    @Test("Re-uploading an artifact with the same filename never shares a key")
    func sameFilenameUploadsGetDistinctKeys() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            func upload(_ bytes: [UInt8]) async throws {
                let (body, boundary) = ImageControllerTests.createArtifactMultipartFormData(
                    kind: "disk-image", filename: "same.qcow2", fileContent: ByteBuffer(bytes: bytes))
                try await f.app.test(.POST, "/api/projects/\(f.projectID)/images/\(imageID)/artifacts") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: f.authToken)
                    req.headers.contentType = HTTPMediaType(
                        type: "multipart", subType: "form-data", parameters: ["boundary": boundary])
                    req.body = ByteBuffer(data: body)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }
            func current() async throws -> ImageArtifact {
                try #require(try await ImageArtifact.query(on: f.app.db).filter(\.$image.$id == imageID).first())
            }

            let first = Self.qcow2Bytes(marker: 1)
            try await upload(first)
            let firstKey = try await current().storagePath

            let second = Self.qcow2Bytes(marker: 2)
            try await upload(second)
            let replaced = try await current()
            #expect(replaced.storagePath != firstKey)
            #expect(f.bytes(at: replaced.storagePath) == second)
            #expect(replaced.checksum == Self.sha256(second))
            #expect(f.bytes(at: firstKey) == nil)
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)
        }
    }

    // MARK: - STR-369: durable deletion intent

    @Test("Artifact deletion keeps its cleanup intent until the store recovers")
    func artifactDeletionSurvivesStoreFailure() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let bytes = Self.qcow2Bytes(marker: 7)
            let key = ImageObjectKey.artifact(
                projectId: f.projectID, imageId: imageID, kind: "kernel", objectId: UUID(), filename: "vmlinux")
            try await f.writeObject(bytes, at: key)
            try await ImageArtifact(
                imageID: imageID, kind: .kernel, format: nil, architecture: .x86_64,
                filename: "vmlinux", size: Int64(bytes.count), checksum: Self.sha256(bytes), storagePath: key
            ).save(on: f.app.db)

            f.store.setDeletesFail(true)
            try await f.app.test(
                .DELETE, "/api/projects/\(f.projectID)/images/\(imageID)/artifacts/kernel"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: f.authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // The row is gone, the bytes are not, and the intent says so.
            #expect(try await ImageArtifact.query(on: f.app.db).count() == 0)
            #expect(f.bytes(at: key) == bytes)
            let failed = try #require(try await ImageObjectDeletion.query(on: f.app.db).first())
            #expect(failed.objectKey == key)
            #expect(failed.isPrefix == false)
            #expect(failed.attempts == 1)
            #expect(failed.lastError?.isEmpty == false)
            #expect(failed.nextAttemptAt > Date())

            // Not due yet: the sweep leaves it alone.
            #expect(await ImageObjectCleanup.sweep(app: f.app) == 0)

            // A due attempt that still fails backs off further.
            try await f.makeCleanupDue()
            #expect(await ImageObjectCleanup.sweep(app: f.app) == 1)
            #expect(try await ImageObjectDeletion.find(failed.id, on: f.app.db)?.attempts == 2)

            // The store recovers; the next due attempt finishes the job.
            f.store.setDeletesFail(false)
            try await f.makeCleanupDue()
            #expect(await ImageObjectCleanup.sweep(app: f.app) == 1)
            #expect(f.bytes(at: key) == nil)
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)

            // Repeating cleanup is a no-op.
            #expect(await ImageObjectCleanup.sweep(app: f.app) == 0)
        }
    }

    @Test("Image deletion keeps its prefix cleanup across a control-plane restart")
    func imageDeletionSurvivesStoreFailureAndRestart() async throws {
        try await withFixture { f in
            let imageID = try await f.makeImage()
            let keys = ["disk-image", "kernel"].map {
                ImageObjectKey.artifact(
                    projectId: f.projectID, imageId: imageID, kind: $0, objectId: UUID(), filename: "blob")
            }
            for key in keys { try await f.writeObject([1, 2, 3], at: key) }
            try await ImageArtifact(
                imageID: imageID, kind: .kernel, format: nil, architecture: .x86_64,
                filename: "blob", size: 3, checksum: Self.sha256([1, 2, 3]), storagePath: keys[1]
            ).save(on: f.app.db)

            f.store.setDeletesFail(true)
            try await f.app.test(.DELETE, "/api/projects/\(f.projectID)/images/\(imageID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: f.authToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await Image.find(imageID, on: f.app.db) == nil)
            #expect(keys.allSatisfy { f.bytes(at: $0) != nil })
            let intent = try #require(try await ImageObjectDeletion.query(on: f.app.db).first())
            #expect(intent.isPrefix)
            #expect(intent.objectKey == ImageObjectKey.imagePrefix(projectId: f.projectID, imageId: imageID))

            // A different control-plane process, with no in-memory state from
            // the one that served the delete, and a healthy store.
            let databaseName = try #require(f.app.storage[TestDatabaseNameKey.self])
            let restarted = try await Application.makeForTesting(database: databaseName, owningDatabase: false)
            do {
                restarted.imageObjectStore = FilesystemImageObjectStore(rootPath: f.rootPath)
                try await f.makeCleanupDue()
                #expect(await ImageObjectCleanup.sweep(app: restarted) == 1)
            } catch {
                try? await restarted.asyncShutdown()
                throw error
            }
            try? await restarted.asyncShutdown()

            #expect(keys.allSatisfy { f.bytes(at: $0) == nil })
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)
        }
    }

    @Test("Two replicas sweeping at once claim disjoint cleanups")
    func concurrentSweepsClaimDisjointIntents() async throws {
        try await withFixture { f in
            for index in 0..<10 {
                _ = try await ImageObjectCleanup.recordKeyDeletion(
                    key: "\(f.projectID)/gone/\(index)", delaySeconds: 0, on: f.app.db)
            }
            let databaseName = try #require(f.app.storage[TestDatabaseNameKey.self])
            let replica = try await Application.makeForTesting(database: databaseName, owningDatabase: false)
            do {
                async let first = ImageObjectCleanup.claimDue(on: f.app.db)
                async let second = ImageObjectCleanup.claimDue(on: replica.db)
                let (a, b) = try await (first, second)
                #expect(Set(a.map(\.id)).isDisjoint(with: b.map(\.id)))
                #expect(a.count + b.count == 10)
            } catch {
                try? await replica.asyncShutdown()
                throw error
            }
            try? await replica.asyncShutdown()
        }
    }
}

// MARK: - Fault-injecting store

/// Wraps a real store so a test can hold writers at chosen points and make
/// deletes fail. Holds are cancellation-aware, like a real slow write.
final class FaultInjectingImageObjectStore: ImageObjectStore, Sendable {
    enum Point: Sendable { case write, finish }

    private struct State {
        var holds: [Point: String] = [:]
        var arrived: [Point: [String]] = [:]
        var finished: [String] = []
        var aborted: [String] = []
        var deletesFail = false
    }

    let base: FilesystemImageObjectStore
    private let state = NIOLockedValueBox(State())

    init(base: FilesystemImageObjectStore) {
        self.base = base
    }

    /// Holds writers whose key contains `marker` at `point`.
    func hold(_ point: Point, keyContaining marker: String) {
        state.withLockedValue { $0.holds[point] = marker }
    }

    func release(_ point: Point) {
        state.withLockedValue { $0.holds[point] = nil }
    }

    func hasArrived(_ point: Point, keyContaining marker: String) -> Bool {
        state.withLockedValue { ($0.arrived[point] ?? []).contains { $0.contains(marker) } }
    }

    func setDeletesFail(_ fail: Bool) {
        state.withLockedValue { $0.deletesFail = fail }
    }

    var finishedKeys: [String] { state.withLockedValue { $0.finished } }
    var abortedKeys: [String] { state.withLockedValue { $0.aborted } }

    fileprivate func pass(_ point: Point, key: String) async throws {
        state.withLockedValue { $0.arrived[point, default: []].append(key) }
        while state.withLockedValue({ $0.holds[point].map { key.contains($0) } ?? false }) {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    fileprivate func recordFinished(_ key: String) {
        state.withLockedValue { $0.finished.append(key) }
    }

    fileprivate func recordAborted(_ key: String) {
        state.withLockedValue { $0.aborted.append(key) }
    }

    private func checkDelete() throws {
        if state.withLockedValue({ $0.deletesFail }) {
            throw ImageError.storageFailed("injected object-store outage")
        }
    }

    func openWriter(key: String) async throws -> any ImageObjectWriter {
        FaultInjectingWriter(base: try await base.openWriter(key: key), key: key, store: self)
    }

    func delete(key: String) async throws {
        try checkDelete()
        try await base.delete(key: key)
    }

    func deletePrefix(_ prefix: String) async throws {
        try checkDelete()
        try await base.deletePrefix(prefix)
    }

    func exists(key: String) async throws -> Bool { try await base.exists(key: key) }

    func size(key: String) async throws -> Int64 { try await base.size(key: key) }

    func stream(key: String, filename: String, on req: Request) async throws -> Response {
        try await base.stream(key: key, filename: filename, on: req)
    }
}

private struct FaultInjectingWriter: ImageObjectWriter {
    let base: any ImageObjectWriter
    let key: String
    let store: FaultInjectingImageObjectStore

    func write(_ buffer: ByteBuffer) async throws {
        try await store.pass(.write, key: key)
        try await base.write(buffer)
    }

    func finish() async throws {
        try await store.pass(.finish, key: key)
        try await base.finish()
        store.recordFinished(key)
    }

    func abort() async {
        await base.abort()
        store.recordAborted(key)
    }
}
