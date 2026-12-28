import Foundation
import NIOCore
import Testing
import Vapor

@testable import App

@Suite("Image object store", .serialized)
final class ImageObjectStoreTests {

    private actor SuspendedMultipartUpload {
        struct Counts: Sendable {
            var uploadedParts = 0
            var completions = 0
            var aborts = 0
        }

        private var counts = Counts()
        private var completionWaiters: [CheckedContinuation<Void, Never>] = []

        func uploadPart(_: ByteBuffer, partNumber: Int) -> String? {
            counts.uploadedParts += 1
            return "etag-\(partNumber)"
        }

        func complete(_: [S3MultipartUploadOperations.CompletedPart]) async {
            counts.completions += 1
            await withCheckedContinuation { continuation in
                completionWaiters.append(continuation)
            }
        }

        func abort() {
            counts.aborts += 1
        }

        func waitUntilCompletionStarts() async {
            while counts.completions == 0 {
                await Task.yield()
            }
        }

        func releaseCompletions() {
            let waiters = completionWaiters
            completionWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func snapshot() -> Counts {
            counts
        }
    }

    // MARK: - Helpers

    static func createTempStorageDirectory() throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
        let storagePath = tempDir.appendingPathComponent("strato-test-storage-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: storagePath, withIntermediateDirectories: true)
        return storagePath
    }

    static func cleanupTempStorageDirectory(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    static func buffer(_ content: String) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: content.utf8.count)
        buffer.writeString(content)
        return buffer
    }

    /// Writes `content` to `key` through the store's streaming writer.
    static func write(_ content: String, to key: String, in store: some ImageObjectStore) async throws {
        let writer = try await store.openWriter(key: key)
        try await writer.write(buffer(content))
        try await writer.finish()
    }

    // MARK: - Key building

    @Test("Artifact key inserts the kind segment so kinds can't collide on filename")
    func artifactKey() {
        let projectId = UUID()
        let imageId = UUID()

        let objectId = UUID()
        let rootfs = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "rootfs", objectId: objectId, filename: "disk.img")
        let disk = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "disk-image", objectId: objectId, filename: "disk.img")

        #expect(rootfs != disk)
        #expect(rootfs == "\(projectId)/\(imageId)/rootfs/\(objectId)/disk.img")
        #expect(disk == "\(projectId)/\(imageId)/disk-image/\(objectId)/disk.img")
    }

    @Test("Every write of the same artifact gets its own key (STR-368)")
    func testArtifactKeysAreUniquePerWrite() {
        let projectId = UUID()
        let imageId = UUID()
        let first = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        let second = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        #expect(first != second)
        #expect(first.hasPrefix(ImageObjectKey.imagePrefix(projectId: projectId, imageId: imageId) + "/"))
    }

    @Test("Image prefix covers every object for one image")
    func imagePrefix() {
        let projectId = UUID()
        let imageId = UUID()

        let prefix = ImageObjectKey.imagePrefix(projectId: projectId, imageId: imageId)

        let disk = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId,
            kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        let kernel = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "kernel", objectId: UUID(), filename: "vmlinuz")
        #expect(disk.hasPrefix(prefix))
        #expect(kernel.hasPrefix(prefix))
    }

    // MARK: - Filesystem backend

    @Test("Filesystem downloads use the binary API media type regardless of extension")
    func binaryDownloads() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let app = try await Application.make(.testing)
        do {
            for filename in ["initramfs.cpio", "disk.iso", "initramfs.cpio.gz", "vmlinux"] {
                let request = Request(application: app, on: app.eventLoopGroup.any())
                let key = "project/image/\(filename)"
                try await Self.write("artifact", to: key, in: store)
                let response = try await store.stream(key: key, filename: filename, on: request)
                #expect(response.status == .ok)
                #expect(response.headers.contentType == .binary)
                let received = try await response.body.collect(on: request.eventLoop).get()
                #expect(received == Self.buffer("artifact"))
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Write then read back content, size and existence")
    func writeAndReadBack() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "project/image/disk.qcow2"

        try await Self.write("hello world", to: key, in: store)

        #expect(try await store.exists(key: key))
        #expect(try await store.size(key: key) == 11)
        let onDisk = try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8)
        #expect(onDisk == "hello world")
    }

    @Test("Multiple writes concatenate in order")
    func multipleWritesConcatenate() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/multi.img"

        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("one"))
        try await writer.write(Self.buffer("two"))
        try await writer.write(Self.buffer("three"))
        try await writer.finish()

        let onDisk = try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8)
        #expect(onDisk == "onetwothree")
    }

    @Test("An empty write produces a zero-byte object")
    func emptyWrite() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/empty.img"

        let writer = try await store.openWriter(key: key)
        try await writer.finish()

        #expect(try await store.exists(key: key))
        #expect(try await store.size(key: key) == 0)
    }

    @Test("An unfinished write leaves nothing at the key")
    func unfinishedWriteIsInvisible() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/partial.img"

        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("half an image"))
        // No finish() — this is the crash/failure path.

        #expect(try await store.exists(key: key) == false)
    }

    @Test("Aborting a write removes the staging file and leaves the key empty")
    func abortCleansUp() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/aborted.img"

        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("doomed"))
        await writer.abort()

        #expect(try await store.exists(key: key) == false)
        // The staging sibling must be gone too, not just unpublished.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: "\(root)/p/i")
        #expect(siblings.isEmpty)
    }

    @Test("Repeated and concurrent finish calls publish exactly once")
    func repeatedFinishIsIdempotent() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/repeated-finish.img"
        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("complete"))

        async let first: Void = writer.finish()
        async let second: Void = writer.finish()
        _ = try await (first, second)
        try await writer.finish()

        #expect(try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8) == "complete")
        await #expect(throws: (any Error).self) {
            try await writer.write(Self.buffer("late"))
        }
    }

    @Test("Abort after finish is harmless, while finish after abort fails")
    func terminalOrderIsEncoded() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        let publishedKey = "p/i/published.img"
        let published = try await store.openWriter(key: publishedKey)
        try await published.write(Self.buffer("kept"))
        try await published.finish()
        await published.abort()
        #expect(try String(contentsOfFile: "\(root)/\(publishedKey)", encoding: .utf8) == "kept")

        let aborted = try await store.openWriter(key: "p/i/aborted-terminal.img")
        await aborted.abort()
        await aborted.abort()
        await #expect(throws: (any Error).self) {
            try await aborted.finish()
        }
    }

    @Test("Overlapping finish and abort settle on one terminal outcome")
    func overlappingTerminalCalls() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/terminal-race.img"
        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("whole object"))

        let finish = Task { try await writer.finish() }
        let abort = Task { await writer.abort() }
        await abort.value
        _ = try? await finish.value

        await #expect(throws: (any Error).self) {
            try await writer.write(Self.buffer("late"))
        }
        if FileManager.default.fileExists(atPath: "\(root)/\(key)") {
            #expect(try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8) == "whole object")
        }
        let siblings = try FileManager.default.contentsOfDirectory(atPath: "\(root)/p/i")
        #expect(!siblings.contains(where: { $0.contains(".partial.") }))
    }

    @Test("Concurrent S3 terminal calls share the in-progress publish")
    func s3TerminalCallsSharePublish() async throws {
        let upload = SuspendedMultipartUpload()
        let writer = S3ImageObjectWriter(
            operations: S3MultipartUploadOperations(
                uploadPart: { buffer, partNumber in
                    await upload.uploadPart(buffer, partNumber: partNumber)
                },
                completeMultipartUpload: { parts in
                    await upload.complete(parts)
                },
                abortMultipartUpload: {
                    await upload.abort()
                }
            )
        )
        try await writer.write(Self.buffer("complete"))

        let firstFinish = Task { try await writer.finish() }
        await upload.waitUntilCompletionStarts()

        let secondFinish = Task { try await writer.finish() }
        let overlappingAbort = Task { await writer.abort() }
        for _ in 0..<10 {
            await Task.yield()
        }

        await upload.releaseCompletions()
        try await firstFinish.value
        try await secondFinish.value
        await overlappingAbort.value
        try await writer.finish()

        let counts = await upload.snapshot()
        #expect(counts.uploadedParts == 1)
        #expect(counts.completions == 1)
        #expect(counts.aborts == 0)
    }

    @Test("Opening a writer sweeps staging files abandoned by an earlier crash")
    func staleStagingFilesAreSwept() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let directory = "\(root)/p/i"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        // What a control plane killed mid-upload leaves behind. Nothing
        // references it, so only this sweep will ever reclaim it.
        let abandoned = "\(directory)/disk.qcow2.partial.\(UUID().uuidString)"
        FileManager.default.createFile(atPath: abandoned, contents: Data("orphan".utf8))
        let longAgo = Date().addingTimeInterval(-FilesystemImageObjectStore.stagingFileTTL - 60)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: abandoned)

        // A staging file from an upload still in flight must survive.
        let inFlight = "\(directory)/other.qcow2.partial.\(UUID().uuidString)"
        FileManager.default.createFile(atPath: inFlight, contents: Data("live".utf8))

        try await Self.write("new upload", to: "p/i/disk.qcow2", in: store)

        #expect(FileManager.default.fileExists(atPath: abandoned) == false)
        #expect(FileManager.default.fileExists(atPath: inFlight) == true)
        // The real object is unaffected by the sweep.
        let onDisk = try String(contentsOfFile: "\(directory)/disk.qcow2", encoding: .utf8)
        #expect(onDisk == "new upload")
    }

    @Test("Opening a writer sweeps stale staging files in sibling per-write directories (STR-368)")
    func staleStagingFilesInSiblingObjectDirectoriesAreSwept() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        // An upload killed mid-write in its own object directory, which no
        // later writer will ever open.
        let crashedDirectory = "\(root)/p/i/kernel/\(UUID())"
        try FileManager.default.createDirectory(atPath: crashedDirectory, withIntermediateDirectories: true)
        let abandoned = "\(crashedDirectory)/vmlinux.partial.\(UUID().uuidString)"
        FileManager.default.createFile(atPath: abandoned, contents: Data("orphan".utf8))
        let longAgo = Date().addingTimeInterval(-FilesystemImageObjectStore.stagingFileTTL - 60)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: abandoned)

        // A sibling upload still in flight must survive.
        let liveDirectory = "\(root)/p/i/kernel/\(UUID())"
        try FileManager.default.createDirectory(atPath: liveDirectory, withIntermediateDirectories: true)
        let inFlight = "\(liveDirectory)/vmlinux.partial.\(UUID().uuidString)"
        FileManager.default.createFile(atPath: inFlight, contents: Data("live".utf8))

        try await Self.write("new upload", to: "p/i/kernel/\(UUID())/vmlinux", in: store)

        #expect(FileManager.default.fileExists(atPath: abandoned) == false)
        #expect(FileManager.default.fileExists(atPath: inFlight) == true)
    }

    @Test("Deleting a per-write key also removes its staging leftovers and directory (STR-368)")
    func deletingPerWriteKeyRemovesItsDirectory() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let objectDirectory = "p/i/disk-image/\(UUID())"
        let key = "\(objectDirectory)/disk.qcow2"

        // An interrupted import: the writer died before publishing, leaving
        // only its staging file. Recovery's cleanup deletes the key.
        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("partial bytes"))
        try await store.delete(key: key)

        #expect(FileManager.default.fileExists(atPath: "\(root)/\(objectDirectory)") == false)

        // A legacy key's shared kind directory is left in place.
        try await Self.write("legacy", to: "p/i/kernel/vmlinux", in: store)
        try await Self.write("other", to: "p/i/kernel/initrd", in: store)
        try await store.delete(key: "p/i/kernel/vmlinux")
        #expect(FileManager.default.fileExists(atPath: "\(root)/p/i/kernel/initrd"))
        await writer.abort()
    }

    @Test("A failed rewrite does not destroy the object already at that key")
    func failedRewritePreservesExisting() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/disk.qcow2"

        try await Self.write("good bytes", to: key, in: store)

        // A second upload to the same key that dies mid-flight.
        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("corrupt"))
        await writer.abort()

        let onDisk = try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8)
        #expect(onDisk == "good bytes")
    }

    @Test("Finishing over an existing key replaces it")
    func overwriteReplaces() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/disk.qcow2"

        try await Self.write("first", to: key, in: store)
        try await Self.write("second", to: key, in: store)

        let onDisk = try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8)
        #expect(onDisk == "second")
    }

    @Test("Delete removes one object and leaves siblings alone")
    func deleteOne() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        try await Self.write("a", to: "p/i/a.img", in: store)
        try await Self.write("b", to: "p/i/b.img", in: store)

        try await store.delete(key: "p/i/a.img")

        #expect(try await store.exists(key: "p/i/a.img") == false)
        #expect(try await store.exists(key: "p/i/b.img"))
    }

    @Test("Deleting a missing object is not an error")
    func deleteMissingIsNoop() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        try await store.delete(key: "p/i/never-existed.img")
    }

    @Test("Delete prefix removes all of an image's typed artifacts")
    func deletePrefixRemovesEverything() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let projectId = UUID()
        let imageId = UUID()

        let disk = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId,
            kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        let kernel = ImageObjectKey.artifact(
            projectId: projectId, imageId: imageId, kind: "kernel", objectId: UUID(), filename: "vmlinuz")
        try await Self.write("disk", to: disk, in: store)
        try await Self.write("kernel", to: kernel, in: store)

        try await store.deletePrefix(ImageObjectKey.imagePrefix(projectId: projectId, imageId: imageId))

        #expect(try await store.exists(key: disk) == false)
        #expect(try await store.exists(key: kernel) == false)
    }

    @Test("Delete prefix leaves other images in the same project alone")
    func deletePrefixIsScopedToOneImage() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let projectId = UUID()
        let doomed = UUID()
        let survivor = UUID()

        let doomedKey = ImageObjectKey.artifact(
            projectId: projectId, imageId: doomed,
            kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        let survivorKey = ImageObjectKey.artifact(
            projectId: projectId, imageId: survivor,
            kind: "disk-image", objectId: UUID(), filename: "s.qcow2")
        try await Self.write("doomed", to: doomedKey, in: store)
        try await Self.write("survivor", to: survivorKey, in: store)

        try await store.deletePrefix(ImageObjectKey.imagePrefix(projectId: projectId, imageId: doomed))

        #expect(try await store.exists(key: doomedKey) == false)
        #expect(try await store.exists(key: survivorKey))
    }

    @Test("Size throws for a missing object")
    func sizeOfMissingThrows() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        await #expect(throws: (any Error).self) {
            _ = try await store.size(key: "p/i/missing.img")
        }
    }

    @Test("Default root path honours IMAGE_STORAGE_PATH, else a platform default")
    func defaultRootPath() {
        let path = FilesystemImageObjectStore.defaultRootPath
        #expect(!path.isEmpty)
        if Environment.get("IMAGE_STORAGE_PATH") == nil {
            #if os(macOS)
            #expect(path.contains("Library/Application Support/strato/images"))
            #else
            #expect(path == "/var/lib/strato/images")
            #endif
        }
    }
}

@Suite("Byte range parsing")
struct ByteRangeRequestTests {

    @Test("Absent header means no range")
    func absentHeader() {
        #expect(ByteRangeRequest.parse(nil, totalSize: 100) == nil)
    }

    @Test("Closed range")
    func closedRange() {
        let range = ByteRangeRequest.parse("bytes=10-19", totalSize: 100)
        #expect(range == ByteRangeRequest(start: 10, end: 19))
    }

    @Test("Open-ended range runs to the last byte")
    func openEndedRange() {
        let range = ByteRangeRequest.parse("bytes=10-", totalSize: 100)
        #expect(range == ByteRangeRequest(start: 10, end: 99))
    }

    @Test("Suffix range counts back from the end")
    func suffixRange() {
        let range = ByteRangeRequest.parse("bytes=-20", totalSize: 100)
        #expect(range == ByteRangeRequest(start: 80, end: 99))
    }

    @Test("A suffix longer than the object clamps to the whole object")
    func oversizeSuffix() {
        let range = ByteRangeRequest.parse("bytes=-500", totalSize: 100)
        #expect(range == ByteRangeRequest(start: 0, end: 99))
    }

    @Test("An end past the object clamps to the last byte")
    func endBeyondObject() {
        let range = ByteRangeRequest.parse("bytes=90-500", totalSize: 100)
        #expect(range == ByteRangeRequest(start: 90, end: 99))
    }

    @Test("A start at or past the end is unsatisfiable, so serve the whole object")
    func startBeyondObject() {
        #expect(ByteRangeRequest.parse("bytes=100-", totalSize: 100) == nil)
        #expect(ByteRangeRequest.parse("bytes=500-600", totalSize: 100) == nil)
    }

    @Test("Multi-range is unsupported and falls back to the whole object")
    func multiRangeUnsupported() {
        // Answering these would need a multipart/byteranges body; serving the
        // whole object is a legal response and no agent asks for them.
        #expect(ByteRangeRequest.parse("bytes=0-9,20-29", totalSize: 100) == nil)
    }

    @Test("Malformed headers fall back to the whole object")
    func malformedHeaders() {
        #expect(ByteRangeRequest.parse("items=0-9", totalSize: 100) == nil)
        #expect(ByteRangeRequest.parse("bytes=abc-def", totalSize: 100) == nil)
        #expect(ByteRangeRequest.parse("bytes=", totalSize: 100) == nil)
        #expect(ByteRangeRequest.parse("bytes=20-10", totalSize: 100) == nil)
    }

    @Test("Header and Content-Range round-trip")
    func headerFormatting() {
        let range = ByteRangeRequest(start: 10, end: 19)
        #expect(range.headerValue == "bytes=10-19")
        #expect(range.contentRangeValue(totalSize: 100) == "bytes 10-19/100")
    }
}
