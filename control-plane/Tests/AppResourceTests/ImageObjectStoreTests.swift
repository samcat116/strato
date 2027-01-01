import Foundation
import NIOCore
import NIOHTTP1
import SotoS3
import Testing
import Vapor
import VaporTesting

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

    /// Answers for one 8-byte object, so the store runs without a server.
    private struct EightByteBucket: AWSHTTPClient {
        static let content = "01234567"

        func execute(
            request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger
        ) async throws -> AWSHTTPResponse {
            if request.method == .HEAD {
                return AWSHTTPResponse(status: .ok, headers: ["Content-Length": "8"])
            }
            guard let range = request.headers.first(name: "Range") else {
                return AWSHTTPResponse(
                    status: .ok, headers: [:], body: .init(buffer: ImageObjectStoreTests.buffer(Self.content)))
            }
            let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            guard bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < 8 else {
                return AWSHTTPResponse(status: .rangeNotSatisfiable, headers: [:])
            }
            let slice = String(Array(Self.content)[bounds[0]...bounds[1]])
            return AWSHTTPResponse(
                status: .partialContent, headers: [:], body: .init(buffer: ImageObjectStoreTests.buffer(slice)))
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

    @Test(
        "Downloads serve ranges up to the last byte and refuse ones past it",
        arguments: ["filesystem", "s3"],
        [
            ("bytes=4-", "4-7", "4567"),
            ("bytes=7-", "7-7", "7"),
            ("bytes=6-8", "6-7", "67"),
            ("bytes=6-500", "6-7", "67"),
            ("bytes=-500", "0-7", "01234567"),
            ("bytes=8-", nil, nil),
            ("Bytes=8-", nil, nil),
            ("bytes=8-9", nil, nil),
            ("bytes=500-", nil, nil),
            ("bytes=8", "", "01234567"),
        ] as [(String, String?, String?)])
    func rangedDownloads(backend: String, range: (String, String?, String?)) async throws {
        let (header, served, content) = range
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let aws = AWSClient(
            credentialProvider: .static(accessKeyId: "test", secretAccessKey: "test"),
            httpClient: EightByteBucket())
        let app = try await Application.make(.testing)
        do {
            let store: any ImageObjectStore
            if backend == "s3" {
                store = S3ImageObjectStore(
                    s3: S3(client: aws, region: .useast1, endpoint: "http://s3.test"), bucket: "images")
            } else {
                let files = FilesystemImageObjectStore(rootPath: root)
                try await Self.write(EightByteBucket.content, to: "p/i/disk.img", in: files)
                store = files
            }
            app.get("download") { try await store.stream(key: "p/i/disk.img", filename: "disk.img", on: $0) }
            try await app.test(.GET, "download", headers: ["Range": header]) { response in
                let contentRange = response.headers.first(name: .contentRange)
                if let served, let content {
                    #expect(response.status == (served.isEmpty ? .ok : .partialContent))
                    #expect(contentRange == (served.isEmpty ? nil : "bytes \(served)/8"))
                    #expect(response.body.string == content)
                    // The S3 body streams without a length, so only the
                    // filesystem response has one to get wrong.
                    if backend == "filesystem" {
                        #expect(response.headers[.contentLength] == ["\(content.utf8.count)"])
                    }
                } else {
                    #expect(response.status == .rangeNotSatisfiable)
                    #expect(contentRange == "bytes */8")
                }
            }
            // A range means nothing on a HEAD, which the same route answers.
            try await app.test(.HEAD, "download", headers: ["Range": header]) { response in
                #expect(response.status == .ok)
                #expect(!response.headers.contains(name: .contentRange))
            }
        } catch {
            try? await aws.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        try await aws.shutdown()
        try await app.asyncShutdown()
    }

    @Test("Writes land in order, are readable by key, and replace an earlier object")
    func writeReadAndReplace() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "project/image/disk.qcow2"

        let writer = try await store.openWriter(key: key)
        for chunk in ["one", "two", "three"] {
            try await writer.write(Self.buffer(chunk))
        }
        try await writer.finish()

        #expect(try await store.exists(key: key))
        #expect(try await store.size(key: key) == 11)
        #expect(try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8) == "onetwothree")

        try await Self.write("second", to: key, in: store)
        #expect(try String(contentsOfFile: "\(root)/\(key)", encoding: .utf8) == "second")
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

    @Test("An unfinished write is invisible at its key, and aborting it removes the staging file")
    func unfinishedWriteIsInvisible() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let key = "p/i/partial.img"

        let writer = try await store.openWriter(key: key)
        try await writer.write(Self.buffer("half an image"))
        // Not finished yet: this is what a crash leaves.
        #expect(try await store.exists(key: key) == false)

        await writer.abort()
        #expect(try await store.exists(key: key) == false)
        // The staging sibling must be gone too, not just unpublished.
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/p/i").isEmpty)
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

    @Test("Delete removes one object, leaves its siblings, and can be repeated")
    func deleteOne() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)

        try await Self.write("a", to: "p/i/a.img", in: store)
        try await Self.write("b", to: "p/i/b.img", in: store)

        // Deleting an object that is already gone is not an error.
        for _ in 0..<2 {
            try await store.delete(key: "p/i/a.img")
        }

        #expect(try await store.exists(key: "p/i/a.img") == false)
        #expect(try await store.exists(key: "p/i/b.img"))
        await #expect(throws: (any Error).self) {
            _ = try await store.size(key: "p/i/a.img")
        }
    }

    @Test("Delete prefix removes every artifact of one image and nothing of another")
    func deletePrefixIsScopedToOneImage() async throws {
        let root = try Self.createTempStorageDirectory()
        defer { Self.cleanupTempStorageDirectory(root) }
        let store = FilesystemImageObjectStore(rootPath: root)
        let projectId = UUID()
        let doomed = UUID()

        let disk = ImageObjectKey.artifact(
            projectId: projectId, imageId: doomed, kind: "disk-image", objectId: UUID(), filename: "d.qcow2")
        let kernel = ImageObjectKey.artifact(
            projectId: projectId, imageId: doomed, kind: "kernel", objectId: UUID(), filename: "vmlinuz")
        let survivor = ImageObjectKey.artifact(
            projectId: projectId, imageId: UUID(), kind: "disk-image", objectId: UUID(), filename: "s.qcow2")
        for key in [disk, kernel, survivor] {
            try await Self.write("bytes", to: key, in: store)
        }

        try await store.deletePrefix(ImageObjectKey.imagePrefix(projectId: projectId, imageId: doomed))

        #expect(try await store.exists(key: disk) == false)
        #expect(try await store.exists(key: kernel) == false)
        #expect(try await store.exists(key: survivor))
    }
}

@Suite("Byte range parsing")
struct ByteRangeRequestTests {

    @Test(
        "A single range is clamped to the object",
        arguments: [
            ("bytes=10-19", 10, 19),
            ("bytes=10-", 10, 99),
            ("bytes=-20", 80, 99),
            ("bytes=-500", 0, 99),
            ("bytes=90-500", 90, 99),
            ("bytes=99-", 99, 99),
        ] as [(String, Int64, Int64)])
    func satisfiableRanges(header: String, start: Int64, end: Int64) throws {
        #expect(try ByteRangeRequest.parse(header, totalSize: 100) == ByteRangeRequest(start: start, end: end))
    }

    /// Answering several ranges would need a multipart/byteranges body; serving
    /// the whole object is a legal response and no agent asks for them.
    @Test(
        "An absent, multiple or malformed range serves the whole object",
        arguments: [
            nil, "bytes=0-9,20-29", "items=0-9", "bytes=abc-def", "bytes=", "bytes=20-10", "bytes=200-150",
        ])
    func wholeObjectRanges(header: String?) throws {
        #expect(try ByteRangeRequest.parse(header, totalSize: 100) == nil)
    }

    @Test(
        "A range that selects no byte is refused with the object's size",
        arguments: [
            ("bytes=100-", 100), ("bytes=100-100", 100), ("bytes=500-600", 100), ("bytes=-0", 100),
            ("bytes=0-", 0), ("bytes=-5", 0),
        ] as [(String, Int64)])
    func unsatisfiableRanges(header: String, totalSize: Int64) throws {
        let error = try #require(throws: Abort.self) {
            try ByteRangeRequest.parse(header, totalSize: totalSize)
        }
        #expect(error.status == .rangeNotSatisfiable)
        #expect(error.headers.first(name: .contentRange) == "bytes */\(totalSize)")
    }

    @Test("Header and Content-Range round-trip")
    func headerFormatting() {
        let range = ByteRangeRequest(start: 10, end: 19)
        #expect(range.headerValue == "bytes=10-19")
        #expect(range.contentRangeValue(totalSize: 100) == "bytes 10-19/100")
    }
}
