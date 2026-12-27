import Crypto
import Foundation
import Logging
import Metrics
import MetricsTestKit
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("ImageCacheService")
struct ImageCacheServiceTests {

    // MARK: - Fixtures

    private static let imageBytes = Data("a cold image that two workloads both want".utf8)

    private static var imageChecksum: String {
        SHA256.hash(data: imageBytes).map { String(format: "%02x", $0) }.joined()
    }

    private func makeImageInfo(artifacts: [ArtifactInfo]? = nil) -> ImageInfo {
        let disk = ArtifactInfo(
            kind: .diskImage, filename: "disk.qcow2", checksum: Self.imageChecksum,
            size: Int64(Self.imageBytes.count),
            downloadURL: "https://control-plane.example/images/disk.qcow2?artifact=disk-image")
        return ImageInfo(
            imageId: UUID(),
            projectId: UUID(),
            architecture: .x86_64,
            artifacts: artifacts ?? [disk]
        )
    }

    private func makeTempDirectory() throws -> String {
        let path = NSTemporaryDirectory() + "/image-cache-tests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// Records every fetch and can hold them all open, so a test can guarantee the window
    /// where the old check-then-download raced: both callers past the cache check, neither
    /// finished downloading.
    private actor FetchRecorder {
        private(set) var fetches = 0
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func beginAndWait() async {
            fetches += 1
            if released { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            released = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    /// A fetcher that writes the fixture bytes to a fresh temp file, mimicking URLSession's
    /// contract of handing the caller ownership of a downloaded temporary file.
    private func recordingFetcher(
        recorder: FetchRecorder, bytes: Data = ImageCacheServiceTests.imageBytes
    ) -> ImageCacheService.Fetcher {
        { _ in
            await recorder.beginAndWait()
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory() + "/download-" + UUID().uuidString)
            try bytes.write(to: tempURL)
            return tempURL
        }
    }

    // MARK: - Telemetry

    @Test("A download is measured once, and a cached image not at all")
    func measuresOnlyDownloads() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }
        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"), cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example", fetch: recordingFetcher(recorder: recorder))
        let imageInfo = makeImageInfo()
        let metrics = TestMetrics()

        try await withMetricsFactory(metrics) {
            for _ in 0..<2 { _ = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage) }
        }

        let fetch = try metrics.expectTimer(
            AgentTelemetry.imageFetchDuration, [("source", "control_plane"), ("outcome", "ok")])
        #expect(fetch.values.count == 1)
        let bytes = try metrics.expectCounter(
            AgentTelemetry.imageDownloadedBytes, [("source", "control_plane")])
        #expect(bytes.totalValue == Int64(Self.imageBytes.count))
    }

    @Test("A download with the wrong content is measured as an error")
    func measuresFailedDownloads() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }
        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"), cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder, bytes: Data("not the image".utf8)))
        let metrics = TestMetrics()

        await withMetricsFactory(metrics) {
            await #expect(throws: ImageCacheError.self) {
                _ = try await service.getArtifactPath(imageInfo: makeImageInfo(), kind: .diskImage)
            }
        }

        _ = try metrics.expectTimer(
            AgentTelemetry.imageFetchDuration, [("source", "control_plane"), ("outcome", "error")])
        #expect(metrics.counters.isEmpty)
    }

    // MARK: - Concurrency

    @Test("Concurrent creates against one cold image download it once and both succeed")
    func concurrentCallersShareOneDownload() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder)
        )
        let imageInfo = makeImageInfo()

        // Two workloads placed on this agent at the same time, both needing the same
        // not-yet-cached image.
        let callers = (0..<2).map { _ in
            Task { try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage) }
        }

        while await recorder.fetches == 0 {
            await Task.yield()
        }
        // Give the second caller time to reach the cache check while the first is suspended
        // mid-download — the exact interleaving that used to produce two downloads racing to
        // publish the same path.
        try await Task.sleep(for: .milliseconds(50))
        await recorder.release()

        let disk = try #require(imageInfo.artifact(ofKind: .diskImage))
        let expectedPath = await service.buildArtifactCachePath(imageInfo: imageInfo, artifact: disk)
        for caller in callers {
            let path = try await caller.value
            #expect(path == expectedPath)
        }

        let fetches = await recorder.fetches
        #expect(fetches == 1)
        #expect(FileManager.default.allFilesRecursively(under: cachePath).allSatisfy { !$0.contains(".partial") })
        let cached = try Data(contentsOf: URL(fileURLWithPath: expectedPath))
        #expect(cached == Self.imageBytes)
    }

    @Test("Concurrent artifact requests for one artifact download it once")
    func concurrentArtifactCallersShareOneDownload() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder)
        )
        let artifact = ArtifactInfo(
            kind: .kernel,
            filename: "vmlinux",
            checksum: Self.imageChecksum,
            size: Int64(Self.imageBytes.count),
            downloadURL: "https://control-plane.example/images/vmlinux"
        )
        let imageInfo = makeImageInfo(artifacts: [artifact])

        let callers = (0..<3).map { _ in
            Task { try await service.getArtifactPath(imageInfo: imageInfo, kind: .kernel) }
        }

        while await recorder.fetches == 0 {
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(50))
        await recorder.release()

        let expectedPath = await service.buildArtifactCachePath(imageInfo: imageInfo, artifact: artifact)
        for caller in callers {
            let path = try await caller.value
            #expect(path == expectedPath)
        }
        let fetches = await recorder.fetches
        #expect(fetches == 1)
    }

    @Test("A replaced artifact does not join the outgoing bytes' flight")
    func differentChecksumDoesNotJoinTheSameFlight() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        // `uploadArtifact` replaces an artifact of a kind in place, so a re-upload under the
        // same filename keeps the destination path and changes only the checksum. A create
        // carrying the new ImageInfo must not join the in-flight download of the old bytes.
        let replacementBytes = Data("the replacement bytes uploaded over the old ones".utf8)
        let replacementChecksum = SHA256.hash(data: replacementBytes)
            .map { String(format: "%02x", $0) }.joined()

        let recorder = FetchRecorder()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: { url in
                await recorder.beginAndWait()
                let tempURL = URL(fileURLWithPath: NSTemporaryDirectory() + "/download-" + UUID().uuidString)
                let bytes = url.absoluteString.contains("v2") ? replacementBytes : Self.imageBytes
                try bytes.write(to: tempURL)
                return tempURL
            }
        )

        let original = makeImageInfo()
        // Same image/project/artifact filename — so the same destination path — but new bytes.
        let originalDisk = try #require(original.artifact(ofKind: .diskImage))
        let replaced = ImageInfo(
            imageId: try UUID(protocolString: original.imageID),
            projectId: try UUID(protocolString: original.projectID),
            architecture: original.architecture,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage, filename: originalDisk.filename,
                    checksum: replacementChecksum, size: Int64(replacementBytes.count),
                    downloadURL: originalDisk.downloadURL + "&v2")
            ]
        )

        let first = Task { try await service.getArtifactPath(imageInfo: original, kind: .diskImage) }
        while await recorder.fetches == 0 {
            await Task.yield()
        }
        let second = Task { try await service.getArtifactPath(imageInfo: replaced, kind: .diskImage) }
        // Let the second caller reach the cache check while the first is mid-download.
        try await Task.sleep(for: .milliseconds(50))
        await recorder.release()

        _ = try await first.value
        _ = try await second.value

        // Two distinct checksums means two flights, not one shared result.
        let fetches = await recorder.fetches
        #expect(fetches == 2)
    }

    @Test("A cached image is served without downloading again")
    func cacheHitSkipsDownload() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder)
        )
        let imageInfo = makeImageInfo()

        _ = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)
        _ = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)

        let fetches = await recorder.fetches
        #expect(fetches == 1)
    }

    @Test("A completed artifact whose filename contains the staging marker survives cleanup")
    func completedArtifactContainingPartialSurvivesCleanup() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder)
        )

        let completedArtifact = ArtifactInfo(
            kind: .diskImage,
            filename: "ubuntu.partial.qcow2",
            checksum: Self.imageChecksum,
            size: Int64(Self.imageBytes.count),
            downloadURL: "https://control-plane.example/images/ubuntu.partial.qcow2")
        let completedImage = makeImageInfo(artifacts: [completedArtifact])
        let completedPath = await service.buildArtifactCachePath(
            imageInfo: completedImage, artifact: completedArtifact)
        try FileManager.default.createDirectory(
            atPath: (completedPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Self.imageBytes.write(to: URL(fileURLWithPath: completedPath))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -100_000)],
            ofItemAtPath: completedPath)
        let abandonedStagingPath = completedPath + ".partial." + UUID().uuidString
        try Data("abandoned download".utf8)
            .write(to: URL(fileURLWithPath: abandonedStagingPath))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -100_000)],
            ofItemAtPath: abandonedStagingPath)

        // Any unrelated miss performs abandoned-staging cleanup before it downloads.
        _ = try await service.getArtifactPath(imageInfo: makeImageInfo(), kind: .diskImage)

        #expect(FileManager.default.fileExists(atPath: completedPath))
        #expect(try Data(contentsOf: URL(fileURLWithPath: completedPath)) == Self.imageBytes)
        #expect(!FileManager.default.fileExists(atPath: abandonedStagingPath))
    }

    // MARK: - Publish

    /// Note: this covers publish *idempotency* — a re-download over an occupied destination
    /// replaces it rather than failing. The narrower interleaving the atomic rename exists for
    /// (the destination appearing between another writer's existence check and its own move)
    /// is not deterministically reproducible from here; the rename(2) publish removes the
    /// window rather than being observable through it.
    @Test("Downloading over an occupied cache path replaces it")
    func publishReplacesAnExistingDestination() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder)
        )
        let imageInfo = makeImageInfo()
        let disk = try #require(imageInfo.artifact(ofKind: .diskImage))
        let destination = await service.buildArtifactCachePath(imageInfo: imageInfo, artifact: disk)

        // Stand in for another writer having published the same image between this caller's
        // cache check and its own publish: bytes that don't match the checksum, so the cache
        // check misses and the download path runs all the way to the rename.
        try FileManager.default.createDirectory(
            atPath: (destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try Data("stale bytes from a concurrent writer".utf8)
            .write(to: URL(fileURLWithPath: destination))

        let path = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)
        #expect(path == destination)
        let cached = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(cached == Self.imageBytes)
    }

    // MARK: - Failures

    @Test("Checksum mismatches fail without publishing bytes to the cache path")
    func checksumMismatchLeavesCacheClean() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = FetchRecorder()
        await recorder.release()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: recordingFetcher(recorder: recorder, bytes: Data("not the expected bytes".utf8))
        )
        let imageInfo = makeImageInfo()

        await #expect(throws: ImageCacheError.self) {
            _ = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)
        }

        let disk = try #require(imageInfo.artifact(ofKind: .diskImage))
        let destination = await service.buildArtifactCachePath(imageInfo: imageInfo, artifact: disk)
        #expect(!FileManager.default.fileExists(atPath: destination))
        // No staging file survives a failed download either.
        #expect(FileManager.default.allFilesRecursively(under: cachePath).allSatisfy { !$0.contains(".partial") })
    }

    @Test("Transient fetch failures are retried, and the retry's bytes are published")
    func transientFailuresAreRetried() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let attempts = Counter()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: { _ in
                let attempt = await attempts.increment()
                if attempt == 1 {
                    throw ImageCacheService.TransientDownloadFailure(reason: "HTTP 503")
                }
                let tempURL = URL(fileURLWithPath: NSTemporaryDirectory() + "/download-" + UUID().uuidString)
                try Self.imageBytes.write(to: tempURL)
                return tempURL
            }
        )
        let imageInfo = makeImageInfo()

        let path = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)
        let cached = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(cached == Self.imageBytes)
        let total = await attempts.value
        #expect(total == 2)
    }

    @Test("A source that keeps failing is asked three times, and the last reason is reported")
    func transientFailuresAreExhausted() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let attempts = Counter()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: { _ in
                throw ImageCacheService.TransientDownloadFailure(reason: "failure \(await attempts.increment())")
            },
            retry: TransferRetry(baseDelay: .milliseconds(1))
        )

        let error = await #expect(throws: ImageCacheError.self) {
            _ = try await service.getArtifactPath(imageInfo: makeImageInfo(), kind: .diskImage)
        }
        guard case .downloadFailed(let reason) = error else {
            Issue.record("expected downloadFailed, got \(String(describing: error))")
            return
        }
        #expect(reason == "failure 3")
        let total = await attempts.value
        #expect(total == 3)
    }

    @Test("An error the fetcher calls terminal is not retried, and surfaces unchanged")
    func terminalFailureIsNotRetried() async throws {
        struct Terminal: Error {}
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let attempts = Counter()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: { _ in
                _ = await attempts.increment()
                throw Terminal()
            }
        )

        await #expect(throws: Terminal.self) {
            _ = try await service.getArtifactPath(imageInfo: makeImageInfo(), kind: .diskImage)
        }
        let total = await attempts.value
        #expect(total == 1)
    }

    /// Downloads are shared between creates, so a create that is cancelled
    /// stops waiting at once but leaves the retries running for the others.
    @Test("A caller cancelled during a retry delay leaves while the shared download carries on")
    func cancelledCallerLeavesSharedDownloadRunning() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let (delays, delayStarted) = AsyncStream.makeStream(of: Void.self)
        let (resume, resumeDelay) = AsyncStream.makeStream(of: Void.self)
        var retry = TransferRetry()
        retry.sleep = { _ in
            delayStarted.yield()
            for await _ in resume { break }
        }
        let attempts = Counter()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://control-plane.example",
            fetch: { _ in
                if await attempts.increment() == 1 {
                    throw ImageCacheService.TransientDownloadFailure(reason: "HTTP 503")
                }
                let tempURL = URL(fileURLWithPath: NSTemporaryDirectory() + "/download-" + UUID().uuidString)
                try Self.imageBytes.write(to: tempURL)
                return tempURL
            },
            retry: retry
        )
        let imageInfo = makeImageInfo()

        let cancelled = Task { _ = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage) }
        for await _ in delays { break }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        resumeDelay.yield()
        let path = try await service.getArtifactPath(imageInfo: imageInfo, kind: .diskImage)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Self.imageBytes)
        let total = await attempts.value
        #expect(total == 2)
    }

    private actor Counter {
        private(set) var value = 0
        func increment() -> Int {
            value += 1
            return value
        }
    }

    // MARK: - Download URL resolution (issue #493)

    private actor URLRecorder {
        private(set) var urls: [URL] = []
        func record(_ url: URL) { urls.append(url) }
    }

    /// A fetcher that records the URL it was asked for and serves the fixture bytes.
    private func urlRecordingFetcher(recorder: URLRecorder) -> ImageCacheService.Fetcher {
        { url in
            await recorder.record(url)
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory() + "/download-" + UUID().uuidString)
            try Self.imageBytes.write(to: tempURL)
            return tempURL
        }
    }

    @Test("A relative download path resolves against the control-plane base URL")
    func relativeDownloadURLResolvesAgainstBase() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = URLRecorder()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://cp.example:8443",
            fetch: urlRecordingFetcher(recorder: recorder)
        )

        // The v13+ wire format: a control-plane-relative path with no scheme,
        // host, or credential — the agent supplies the base it already dials.
        let imageId = UUID()
        let projectId = UUID()
        let info = ImageInfo(
            imageId: imageId,
            projectId: projectId,
            architecture: .x86_64,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage, filename: "disk.qcow2", checksum: Self.imageChecksum,
                    size: Int64(Self.imageBytes.count),
                    downloadURL: "/api/projects/\(projectId)/images/\(imageId)/download?artifact=disk-image")
            ]
        )

        _ = try await service.getArtifactPath(imageInfo: info, kind: .diskImage)

        let fetched = await recorder.urls
        #expect(
            fetched.map(\.absoluteString) == [
                "https://cp.example:8443/api/projects/\(projectId)/images/\(imageId)/download?artifact=disk-image"
            ])
    }

    @Test("An absolute download URL passes through unresolved")
    func absoluteDownloadURLPassesThrough() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let recorder = URLRecorder()
        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://cp.example:8443",
            fetch: urlRecordingFetcher(recorder: recorder)
        )

        _ = try await service.getArtifactPath(imageInfo: makeImageInfo(), kind: .diskImage)

        let fetched = await recorder.urls
        #expect(
            fetched.map(\.absoluteString)
                == ["https://control-plane.example/images/disk.qcow2?artifact=disk-image"])
    }

    @Test("A missing requested artifact fails explicitly")
    func missingArtifactFailsExplicitly() async throws {
        let cachePath = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: cachePath) }

        let service = ImageCacheService(
            logger: Logger(label: "test"),
            cachePath: cachePath,
            controlPlaneURL: "https://cp.example:8443"
        )

        await #expect(throws: ImageCacheError.self) {
            try await service.getArtifactPath(
                imageInfo: makeImageInfo(artifacts: []), kind: .diskImage)
        }
    }
}

extension FileManager {
    /// Every file under `path`, recursively, as relative paths — used to assert that no
    /// staging artifacts are left behind.
    fileprivate func allFilesRecursively(under path: String) -> [String] {
        guard let enumerator = enumerator(atPath: path) else { return [] }
        return enumerator.compactMap { $0 as? String }
    }
}
