import Foundation
import Logging
import StratoShared
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Service for managing local image cache on the agent
public actor ImageCacheService {
    private static let stalePartialAge: TimeInterval = 24 * 60 * 60

    private let logger: Logger
    private let cachePath: String
    /// Base the control plane's relative download paths resolve against — the
    /// HTTP(S) flavor of the WebSocket URL the agent dials, i.e. the Envoy
    /// mTLS listener. Download URLs carry no credential; the fetcher
    /// authenticates with the agent's SVID (issue #493).
    private let controlPlaneURL: String
    /// Byte budget for the whole cache; nil means unbounded (the historical
    /// behavior). Enforced by LRU eviction of whole image directories before
    /// each download.
    private let maxCacheSizeBytes: Int64?
    /// Collapses concurrent requests for the same cache entry into one download.
    ///
    /// The check-then-download path suspends on the network, and actors are reentrant across
    /// suspension points, so without this two creates placed on this agent against the same
    /// cold image would both miss the cache and both download to the same destination.
    private let downloads = SingleFlight<String>()

    /// The dedup key for one cache entry: destination path *and* expected checksum.
    ///
    /// The path alone is not enough. `uploadArtifact` replaces an artifact of a given kind in
    /// place, so re-uploading under the same filename leaves the destination path unchanged
    /// while the checksum and download URL change. Keyed on path alone, a create carrying the
    /// new `ImageInfo` would join the in-flight download of the *old* bytes and take its result
    /// without ever checking its own checksum. Including the checksum means a caller only ever
    /// joins a flight fetching the bytes it actually asked for.
    private func flightKey(path: String, checksum: String) -> String {
        "\(path)\u{0}\(checksum.lowercased())"
    }
    /// Fetches one URL to a local temporary file, whose ownership passes to the caller.
    /// Injectable so tests can exercise the cache and its concurrency without a network.
    private let fetch: Fetcher
    /// Transient network failures (timeouts, connection resets, 5xx) abort an
    /// entire VM create if a single attempt is all they get.
    private let retry: TransferRetry

    /// Fetches `url` to a temporary file and returns its location. Throws
    /// `TransientDownloadFailure` for failures worth retrying (network errors, 5xx, 408, 429)
    /// and any other error for failures that won't change within the operation.
    public typealias Fetcher = @Sendable (URL) async throws -> URL

    /// A download failure that another attempt might get past.
    public struct TransientDownloadFailure: Error {
        public let reason: String
        public init(reason: String) {
            self.reason = reason
        }
    }

    /// Default cache path for images (platform-specific)
    public static var defaultCachePath: String {
        #if os(macOS)
        // On macOS, use user's cache directory (writable without root)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Caches/strato/images"
        #else
        // On Linux, use system cache directory
        return "/var/cache/strato/images"
        #endif
    }

    public init(
        logger: Logger,
        cachePath: String? = nil,
        controlPlaneURL: String,
        maxCacheSizeBytes: Int64? = nil,
        fetch: @escaping Fetcher = ImageCacheService.defaultFetch
    ) {
        self.init(
            logger: logger, cachePath: cachePath, controlPlaneURL: controlPlaneURL,
            maxCacheSizeBytes: maxCacheSizeBytes, fetch: fetch, retry: TransferRetry())
    }

    /// Lets tests replace the retry schedule.
    init(
        logger: Logger,
        cachePath: String?,
        controlPlaneURL: String,
        maxCacheSizeBytes: Int64? = nil,
        fetch: @escaping Fetcher,
        retry: TransferRetry
    ) {
        self.logger = logger
        self.cachePath = cachePath ?? Self.defaultCachePath
        self.controlPlaneURL = controlPlaneURL
        self.maxCacheSizeBytes = maxCacheSizeBytes
        self.fetch = fetch
        self.retry = retry

        // Ensure cache directory exists
        do {
            try FileManager.default.createDirectory(
                atPath: self.cachePath,
                withIntermediateDirectories: true,
                attributes: nil
            )
            logger.info("Image cache service initialized", metadata: ["cachePath": .string(self.cachePath)])
        } catch {
            logger.error("Failed to create cache directory: \(error)", metadata: ["cachePath": .string(self.cachePath)])
        }
    }

    // MARK: - Cache Operations

    /// Reduce a control-plane-supplied filename to a single, in-directory path
    /// component. The control plane already validates upload filenames, but this
    /// privileged daemon must not rely solely on that boundary: a `..`/`/`-laden
    /// value from a buggy or compromised control plane would otherwise write a
    /// checksum-valid download outside the cache root. Traversal reduces to a
    /// fixed placeholder rather than escaping.
    static func safeComponent(_ raw: String) -> String {
        let component = (raw as NSString).lastPathComponent
        if component.isEmpty || component == "." || component == ".." || component.contains("/") {
            return "_invalid_"
        }
        return component
    }

    /// The eviction unit: everything cached for one image lives under
    /// {cachePath}/{projectId}/{imageId}, and its mtime is the image's
    /// last-use marker.
    private func imageDirectory(imageInfo: ImageInfo) -> String {
        return "\(cachePath)/\(imageInfo.projectID)/\(imageInfo.imageID)"
    }

    /// All cached image directories (the second level of the
    /// {projectId}/{imageId} layout).
    private func cacheEntryDirectories() -> [String] {
        let fileManager = FileManager.default
        var entries: [String] = []
        for project in (try? fileManager.contentsOfDirectory(atPath: cachePath)) ?? [] {
            let projectPath = cachePath + "/" + project
            for image in (try? fileManager.contentsOfDirectory(atPath: projectPath)) ?? [] {
                entries.append(projectPath + "/" + image)
            }
        }
        return entries
    }

    /// Evicts least-recently-used images until the cache (plus the download
    /// about to land in `entryDirectory`) fits the configured budget. No-op
    /// when no budget is configured. The target image's own directory is
    /// touched first so partial multi-artifact entries are never evicted out
    /// from under the download that is adding to them.
    private func makeRoom(forIncomingBytes incomingBytes: Int64, into entryDirectory: String) {
        DiskCacheLRU.removeStaleStaging(
            candidates: stagingFiles(),
            olderThan: Self.stalePartialAge,
            logger: logger)
        guard let maxCacheSizeBytes else { return }
        if FileManager.default.fileExists(atPath: entryDirectory) {
            DiskCacheLRU.touch(entryDirectory: entryDirectory)
        }
        DiskCacheLRU.sweep(
            entryDirectories: cacheEntryDirectories(),
            budgetBytes: maxCacheSizeBytes,
            incomingBytes: max(0, incomingBytes),
            logger: logger
        )
        pruneEmptyProjectDirectories()
    }

    private func stagingFiles() -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: cachePath) else { return [] }
        var paths: [String] = []
        while let relative = enumerator.nextObject() as? String {
            let name = (relative as NSString).lastPathComponent
            if Self.isStagingFilename(name) {
                paths.append(cachePath + "/" + relative)
            }
        }
        return paths
    }

    /// Download staging siblings end in `.partial.<UUID>`. Matching the full
    /// suffix keeps completed, control-plane-approved names such as
    /// `ubuntu.partial.qcow2` out of abandoned-download cleanup.
    private static func isStagingFilename(_ name: String) -> Bool {
        guard let marker = name.range(of: ".partial.", options: .backwards),
            marker.lowerBound != name.startIndex
        else { return false }
        let suffix = String(name[marker.upperBound...])
        return suffix.count == 36 && UUID(uuidString: suffix) != nil
    }

    /// Removes project-level directories left empty by eviction so the cache
    /// root doesn't accumulate husks.
    private func pruneEmptyProjectDirectories() {
        let fileManager = FileManager.default
        for project in (try? fileManager.contentsOfDirectory(atPath: cachePath)) ?? [] {
            let projectPath = cachePath + "/" + project
            if let contents = try? fileManager.contentsOfDirectory(atPath: projectPath), contents.isEmpty {
                try? fileManager.removeItem(atPath: projectPath)
            }
        }
    }

    /// Builds the local cache path for a specific typed artifact. Artifacts are
    /// namespaced by kind so a kernel and a rootfs with colliding filenames
    /// never overwrite each other.
    /// Structure: {cachePath}/{projectId}/{imageId}/{kind}/{filename}
    public func buildArtifactCachePath(imageInfo: ImageInfo, artifact: ArtifactInfo) -> String {
        return
            "\(cachePath)/\(imageInfo.projectID)/\(imageInfo.imageID)/\(artifact.kind.protocolValue)/\(Self.safeComponent(artifact.filename))"
    }

    // MARK: - Artifact Operations

    /// Returns the local path to a specific typed artifact, downloading and
    /// verifying it if it isn't cached.
    public func getArtifactPath(imageInfo: ImageInfo, kind: ArtifactKind) async throws -> String {
        guard let artifact = imageInfo.artifact(ofKind: kind) else {
            throw ImageCacheError.artifactNotFound(kind.protocolValue)
        }

        let cachedPath = buildArtifactCachePath(imageInfo: imageInfo, artifact: artifact)
        let key = flightKey(path: cachedPath, checksum: artifact.checksum)
        return try await downloads.run(key: key) {
            try await self.resolveArtifactPath(
                imageInfo: imageInfo, artifact: artifact, kind: kind, cachedPath: cachedPath)
        }
    }

    private func resolveArtifactPath(
        imageInfo: ImageInfo, artifact: ArtifactInfo, kind: ArtifactKind, cachedPath: String
    ) async throws -> String {
        if try await isArtifactCached(cachedPath: cachedPath, checksum: artifact.checksum) {
            DiskCacheLRU.touch(entryDirectory: imageDirectory(imageInfo: imageInfo))
            logger.info(
                "Artifact found in cache",
                metadata: [
                    "imageId": .string(imageInfo.imageID),
                    "kind": .string(kind.protocolValue),
                    "path": .string(cachedPath),
                ])
            return cachedPath
        }

        logger.info(
            "Artifact not in cache, downloading",
            metadata: [
                "imageId": .string(imageInfo.imageID),
                "kind": .string(kind.protocolValue),
                "url": .string(artifact.downloadURL),
            ])

        makeRoom(forIncomingBytes: artifact.size, into: imageDirectory(imageInfo: imageInfo))
        try await downloadArtifact(
            from: artifact.downloadURL,
            checksum: artifact.checksum,
            sizeBytes: artifact.size,
            imageId: try UUID(protocolString: imageInfo.imageID),
            kind: kind,
            to: cachedPath
        )
        return cachedPath
    }

    /// Checks whether a cached artifact file exists with a matching checksum,
    /// deleting it if the checksum no longer matches.
    private func isArtifactCached(cachedPath: String, checksum: String) async throws -> Bool {
        guard FileManager.default.fileExists(atPath: cachedPath) else {
            return false
        }
        let actualChecksum = try computeChecksum(filePath: cachedPath)
        let isValid = actualChecksum.lowercased() == checksum.lowercased()
        if !isValid {
            try? FileManager.default.removeItem(atPath: cachedPath)
        }
        return isValid
    }

    /// Downloads a single artifact to `localPath` and verifies its checksum.
    private func downloadArtifact(
        from downloadURL: String,
        checksum: String,
        sizeBytes: Int64,
        imageId: UUID,
        kind: ArtifactKind,
        to localPath: String
    ) async throws {
        let started = ContinuousClock.now
        do {
            try await fetchVerifiedFile(
                from: downloadURL, checksum: checksum, sizeBytes: sizeBytes, to: localPath)
        } catch {
            AgentTelemetry.recordImageFetch(.controlPlane, outcome: .init(error), elapsed: .now - started)
            throw error
        }
        AgentTelemetry.recordImageFetch(
            .controlPlane, outcome: .ok, elapsed: .now - started, downloadedBytes: sizeBytes)

        logger.info(
            "Artifact downloaded and verified",
            metadata: [
                "imageId": .string(imageId.uuidString),
                "kind": .string(kind.protocolValue),
                "path": .string(localPath),
            ])
    }

    // MARK: - Download plumbing

    /// The full download path: free-space precheck, download with retries,
    /// checksum verification on a staging file, then atomic publish. The
    /// final path only ever holds verified, complete bytes.
    private func fetchVerifiedFile(
        from downloadURL: String, checksum: String, sizeBytes: Int64, to localPath: String
    ) async throws {
        let directoryPath = (localPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directoryPath,
            withIntermediateDirectories: true,
            attributes: nil
        )

        // Fail fast with a clear message rather than dying mid-download with
        // an opaque I/O error. The advertised size is known up front.
        if sizeBytes > 0, let free = HostPreflight.freeDiskSpace(atPath: directoryPath), free < sizeBytes {
            throw ImageCacheError.insufficientDiskSpace(
                "need \(sizeBytes) bytes for the download but only \(free) bytes are free on the filesystem "
                    + "backing \(directoryPath). Free up space or point the image cache at a larger filesystem.")
        }

        guard let url = resolveDownloadURL(downloadURL) else {
            throw ImageCacheError.invalidURL(downloadURL)
        }

        let tempURL = try await downloadWithRetry(from: url)

        // Stage next to the destination: the system temp directory may be a
        // different filesystem, in which case moveItem degrades to a copy —
        // doing that into a `.partial` sibling keeps the final rename atomic
        // and means an interrupted copy never masquerades as a cached image.
        // The staging name is unique per download so a concurrent writer of the
        // same image (another agent process, or a stale `.partial` left by a
        // crash) can't have its bytes clobbered mid-copy.
        let stagingPath = localPath + ".partial." + UUID().uuidString
        do {
            try FileManager.default.moveItem(at: tempURL, to: URL(fileURLWithPath: stagingPath))

            // Verify before publishing, so the cache path never holds
            // corrupted bytes even transiently.
            let actualChecksum = try computeChecksum(filePath: stagingPath)
            guard actualChecksum.lowercased() == checksum.lowercased() else {
                throw ImageCacheError.checksumMismatch(expected: checksum, actual: actualChecksum)
            }

            try publish(stagingPath: stagingPath, to: localPath)
        } catch {
            try? FileManager.default.removeItem(atPath: stagingPath)
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    /// Publishes verified staged bytes at their final cache path.
    ///
    /// Uses POSIX rename(2) rather than FileManager: rename(2) atomically replaces an existing
    /// destination on the same filesystem whether or not it is already there, so a destination
    /// that appeared concurrently (another writer publishing the same image) is a no-op rather
    /// than an error. FileManager's moveItem throws when the destination exists, which made the
    /// old check-then-move a race that failed healthy creates.
    private func publish(stagingPath: String, to localPath: String) throws {
        guard rename(stagingPath, localPath) == 0 else {
            let code = errno
            throw ImageCacheError.storageFailed(
                "publishing \(stagingPath) to \(localPath) failed: \(String(cString: strerror(code)))")
        }
    }

    /// Resolves a download URL from the control plane: relative paths (the
    /// v13+ wire format) resolve against the control-plane base the agent
    /// dials; absolute URLs pass through untouched.
    private func resolveDownloadURL(_ downloadURL: String) -> URL? {
        if let absolute = URL(string: downloadURL), absolute.scheme != nil {
            return absolute
        }
        guard let base = URL(string: controlPlaneURL) else { return nil }
        return URL(string: downloadURL, relativeTo: base)?.absoluteURL
    }

    /// Downloads `url` to a temporary file, retrying transient failures with
    /// backoff. Returns the temporary file URL of a completed HTTP 200 body.
    private func downloadWithRetry(from url: URL) async throws -> URL {
        try await retry.run("Retrying download after transient failure", url: url, logger: logger) {
            do {
                return .success(try await fetch(url))
            } catch let error as TransientDownloadFailure {
                return .retry(ImageCacheError.downloadFailed(error.reason))
            }
        }
    }

    /// The fallback fetcher: one URLSession download, with server-side and throttling
    /// failures reported as transient. Other statuses (403, 404) are not going to change
    /// within this operation, so they surface as-is and end the retry loop. Production
    /// agents inject an SVID-backed mTLS fetcher instead (issue #493); this default
    /// carries no client certificate and only suits tests and plain-HTTP sources.
    public static let defaultFetch: Fetcher = { url in
        let tempURL: URL
        let response: URLResponse
        do {
            (tempURL, response) = try await URLSession.shared.download(from: url)
        } catch let error as URLError {
            // Network-level errors are transient by nature.
            throw TransientDownloadFailure(reason: error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw ImageCacheError.downloadFailed("non-HTTP response")
        }
        guard httpResponse.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tempURL)
            if RetryClassification.isRetryableStatus(httpResponse.statusCode) {
                throw TransientDownloadFailure(reason: "HTTP \(httpResponse.statusCode)")
            }
            throw ImageCacheError.downloadFailed("HTTP \(httpResponse.statusCode)")
        }
        return tempURL
    }

    /// Computes SHA256 checksum of a file
    private func computeChecksum(filePath: String) throws -> String {
        do {
            return try FileHashing.sha256Hex(ofFileAt: filePath)
        } catch {
            throw ImageCacheError.fileNotFound(filePath)
        }
    }

}

// MARK: - ImageSource Conformance

/// The storage layer pulls image bytes through this hook when materializing disks.
extension ImageCacheService: ImageSource {
    public func localImagePath(for imageInfo: ImageInfo, kind: ArtifactKind) async throws -> String {
        try await getArtifactPath(imageInfo: imageInfo, kind: kind)
    }
}

// MARK: - Errors

public enum ImageCacheError: Error, LocalizedError {
    case invalidURL(String)
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case fileNotFound(String)
    case artifactNotFound(String)
    case storageFailed(String)
    case insufficientDiskSpace(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid download URL: \(url)"
        case .downloadFailed(let reason):
            return "Image download failed: \(reason)"
        case .checksumMismatch(let expected, let actual):
            return "Checksum mismatch. Expected: \(expected), Actual: \(actual)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .artifactNotFound(let kind):
            return "Image has no \(kind) artifact"
        case .storageFailed(let reason):
            return "Storage operation failed: \(reason)"
        case .insufficientDiskSpace(let reason):
            return "Insufficient disk space: \(reason)"
        }
    }
}

extension ImageCacheError: ClassifiableError {
    public var failureClassification: FailureClassification {
        switch self {
        case .invalidURL, .artifactNotFound:
            // Nothing on this host will change these; retrying the same
            // operation only delays the report.
            return .permanent
        case .insufficientDiskSpace:
            // The cache's own LRU sweep or an operator can free capacity
            // without changing the workload's desired generation.
            return .blocked
        case .downloadFailed, .checksumMismatch, .fileNotFound, .storageFailed:
            return .transient
        }
    }
}
