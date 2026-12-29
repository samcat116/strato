import Foundation
import Vapor
import Fluent
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
import NIOPosix
import Crypto

/// Protocol for image fetch services (enables testing with mocks)
protocol ImageFetchServiceProtocol: Sendable {
    /// Fetches a single typed artifact from its `sourceURL` in the background.
    /// The fetch only proceeds if it can claim the artifact's import lease
    /// (see `ImageImportLease`), so calling this for an artifact another
    /// worker owns, or one already finished, is a harmless no-op.
    func startArtifactFetch(artifactId: UUID) async throws

    /// Stops this process's fetch of an artifact that was just deleted or
    /// replaced. Only a latency optimisation: a fetch elsewhere notices at its
    /// next lease renewal, and no fetch can publish once its row is gone.
    func cancelArtifactFetch(artifactId: UUID) async
}

extension ImageFetchServiceProtocol {
    func cancelArtifactFetch(artifactId: UUID) async {}
}

/// The import's lease was lost: the artifact was deleted, replaced, or
/// reclaimed by another worker after this one's lease lapsed. The worker
/// stands down without touching the row.
struct ImageImportLeaseLost: Error {}

/// The worker could not keep its lease for reasons unrelated to the import (a
/// database outage). The import is handed back, unfinished, for a retry.
struct ImageImportInterrupted: Error {}

/// Actor service for managing background image fetches from URLs
actor ImageFetchService: ImageFetchServiceProtocol {
    private let app: Application
    private let timing: ImageImportLease.Timing
    private var activeArtifactFetches: [UUID: Task<Void, Error>] = [:]

    /// Progress update interval in bytes (update every 1MB)
    private let progressUpdateInterval: Int64 = 1024 * 1024

    init(app: Application, timing: ImageImportLease.Timing = .standard) {
        self.app = app
        self.timing = timing
    }

    /// Starts fetching a single artifact from its source URL, unless this
    /// process is already fetching it. Exclusivity across processes comes
    /// from the lease claim, not from this dictionary.
    func startArtifactFetch(artifactId: UUID) async throws {
        guard activeArtifactFetches[artifactId] == nil else { return }
        activeArtifactFetches[artifactId] = Task {
            try await performArtifactFetch(artifactId: artifactId)
        }
    }

    func cancelArtifactFetch(artifactId: UUID) async {
        activeArtifactFetches[artifactId]?.cancel()
    }

    /// Claims the artifact's import, downloads its bytes to the claim's own
    /// key, and publishes size/checksum/format with a fenced `.ready` update.
    /// Every database write after the claim is conditional on still holding
    /// it, so a worker that lost the artifact can't overwrite its successor.
    private func performArtifactFetch(artifactId: UUID) async throws {
        defer { activeArtifactFetches.removeValue(forKey: artifactId) }
        try Task.checkCancellation()
        let db = app.db
        let logger = app.logger
        let store = app.imageObjectStore
        let timing = self.timing

        let claimStarted = ContinuousClock.now
        guard
            let claim = try await ImageImportLease.claim(
                artifactID: artifactId, token: UUID(), timing: timing, on: db)
        else {
            // Deleted, finished, owned by a live worker elsewhere, or out of
            // attempts — none of which is this worker's to act on.
            logger.debug(
                "Artifact fetch not claimed", metadata: ["artifact_id": .string(artifactId.uuidString)])
            return
        }
        let keeper = ImageImportLeaseKeeper(
            claim: claim, timing: timing, db: db, logger: logger, claimedAt: claimStarted)

        logger.info(
            "Starting artifact fetch",
            metadata: [
                "artifact_id": .string(artifactId.uuidString),
                "kind": .string(claim.kind.protocolValue),
                "source_url": .string(ImageArtifact.publicSourceURL(claim.sourceURL)),
                "attempt": .stringConvertible(claim.attempt),
            ])
        try await recomputeImageStatus(imageId: claim.imageID, db: db)

        do {
            guard let url = URL(string: claim.sourceURL) else {
                throw ImageError.downloadFailed("Invalid source URL")
            }
            let validateDisk = claim.kind == .diskImage || claim.kind == .rootfs
            let (size, checksum, format, headerBytes) = try await keeper.whileRenewing {
                try await self.downloadFile(
                    from: url, to: claim.storagePath, in: store,
                    validateDisk: validateDisk,
                    beforePublish: { try await keeper.confirmBeforePublish() }
                ) { progress in
                    // Progress is cosmetic; only a lost claim matters here.
                    if (try? await ImageImportLease.recordProgress(claim, progress: progress, on: db)) == false {
                        throw ImageImportLeaseLost()
                    }
                }
            }

            if let expected = claim.expectedChecksum, expected != checksum {
                try? await store.delete(key: claim.storagePath)
                logger.warning(
                    "Artifact checksum mismatch",
                    metadata: [
                        "artifact_id": .string(artifactId.uuidString),
                        "expected": .string(expected),
                        "actual": .string(checksum),
                    ])
                throw ImageError.downloadFailed(
                    "Checksum verification failed: expected \(expected), got \(checksum)")
            }

            // Kernel/initramfs are opaque; only disk-like artifacts carry a format.
            let published = try await ImageImportLease.publishReady(
                claim,
                size: size,
                checksum: checksum,
                format: validateDisk ? format : nil,
                virtualSize: validateDisk
                    ? ImageValidationService.virtualSize(
                        format: format, storedSize: size, headerBytes: headerBytes) : nil,
                on: db)
            guard published else { throw ImageImportLeaseLost() }

            try await recomputeImageStatus(imageId: claim.imageID, db: db)

            logger.info(
                "Artifact fetch completed",
                metadata: [
                    "artifact_id": .string(artifactId.uuidString),
                    "size": .stringConvertible(size),
                ])
        } catch is ImageImportLeaseLost {
            // Superseded. The key is this claim's alone, so whatever it holds
            // is unreachable; remove it now rather than waiting for the
            // collection the replacing request scheduled.
            try? await store.delete(key: claim.storagePath)
            logger.info(
                "Artifact fetch stood down: its import was deleted, replaced, or reclaimed",
                metadata: ["artifact_id": .string(artifactId.uuidString)])
            try? await recomputeImageStatus(imageId: claim.imageID, db: db)
        } catch let error
            where error is CancellationError || error is ImageImportInterrupted || app.didShutdown
        {
            // Nothing about the import failed (this includes the HTTP client
            // going away under a shutting-down control plane); give it back
            // for a retry. If the claim is already gone (a delete or
            // replacement cancelled us), nothing will ever name this claim's
            // key, so remove whatever the writer may have published there.
            let released = (try? await ImageImportLease.release(claim, on: db)) ?? false
            if !released {
                try? await store.delete(key: claim.storagePath)
            }
            try? await recomputeImageStatus(imageId: claim.imageID, db: db)
            throw error
        } catch {
            logger.error(
                "Artifact fetch failed: \(error)",
                metadata: ["artifact_id": .string(artifactId.uuidString)])
            _ = try await ImageImportLease.fail(claim, message: error.localizedDescription, on: db)
            try await recomputeImageStatus(imageId: claim.imageID, db: db)
            throw error
        }
    }

    /// Recomputes the parent image's status from its (freshly loaded) artifact
    /// set, including download and error lifecycle when no bootable set exists.
    private func recomputeImageStatus(imageId: UUID, db: Database) async throws {
        guard let image = try await Image.find(imageId, on: db) else { return }
        try await image.recomputeStatus(on: db)
    }

    /// How many redirects a fetch may follow. Matches AsyncHTTPClient's default
    /// `RedirectConfiguration()` limit; we resolve them by hand (see
    /// `downloadFile`) so every hop can be SSRF-checked before it's connected.
    private static let maxRedirects = 5

    /// Hard ceiling on a server-side URL/artifact download. The multipart
    /// upload path is already bounded by `ImageController.maxUploadBytes`; the
    /// URL-fetch path had no equivalent, so a `sourceURL` serving an arbitrarily
    /// large or endless stream could fill the control plane's image-storage
    /// volume. Kept in sync with `ImageController.maxUploadBytes` (4 GiB).
    private static let maxDownloadBytes: Int64 = 4 * 1024 * 1024 * 1024

    private typealias DownloadResult = (
        size: Int64, checksum: String, format: ImageFormat, headerBytes: [UInt8]
    )

    /// What one hop of the redirect chain resolved to.
    private enum HopOutcome {
        case redirect(URL)
        case completed(DownloadResult)
    }

    /// Downloads a file from `url` into `key`, invoking `onProgress` with a
    /// 0–99 percentage as bytes arrive. Every request it makes — the initial one
    /// and every redirect hop — goes through the guarded client.
    private func downloadFile(
        from url: URL,
        to key: String,
        in store: any ImageObjectStore,
        validateDisk: Bool,
        beforePublish: @escaping @Sendable () async throws -> Void,
        onProgress: @escaping @Sendable (Int) async throws -> Void
    ) async throws -> DownloadResult {
        let guarded = app.guardedHTTPClient

        var headers = HTTPHeaders()
        headers.add(name: "User-Agent", value: "Strato/1.0")
        headers.add(name: "Accept", value: "*/*")

        // Redirects are followed BY HAND rather than by AsyncHTTPClient so the
        // guard sees every hop's host: an attacker-controlled `sourceURL` may
        // pass validation and then 3xx to `169.254.169.254` or an internal
        // service, which auto-follow would fetch unchecked. Every distro in the
        // catalog that isn't a direct CDN link (Fedora, openSUSE, Rocky) is
        // reached through a mirror redirector, so following them (up to the same
        // limit as the default config) still matters — `ImageFetchRedirectTests`
        // pins that behaviour.
        //
        // Each hop is its own guarded request, so each is validated *and* pinned
        // to the address that validation approved: `dnsOverride` is fixed at
        // client construction, so a hop cannot ride on the previous hop's pin.
        var currentURL = url
        for _ in 0...Self.maxRedirects {
            let outcome = try await guarded.withStreamedResponse(
                url: currentURL, method: .GET, headers: headers, timeout: .minutes(30)
            ) { response -> HopOutcome in
                // 3xx with a Location: resolve against the current URL and loop,
                // so the next hop is validated and pinned before it is connected.
                //
                // The redirect's own body is deliberately left unread. The
                // streaming contract is consume-or-cancel, and this is the
                // cancel: returning without iterating drops the body sequence,
                // and the guarded client then shuts this hop's client down —
                // which closes the connection rather than leaving a half-read
                // response holding it. Reading a redirect body would mean
                // buffering an attacker-chosen payload for nothing.
                if (300...399).contains(response.status.code),
                    let location = response.headers.first(name: "location"),
                    let next = URL(string: location, relativeTo: currentURL)?.absoluteURL
                {
                    return .redirect(next)
                }
                guard response.status == .ok else {
                    throw ImageError.downloadFailed(
                        "HTTP \(response.status.code): \(response.status.reasonPhrase)")
                }
                return .completed(
                    try await self.streamBody(
                        of: response, to: key, in: store, validateDisk: validateDisk,
                        beforePublish: beforePublish, onProgress: onProgress))
            }

            switch outcome {
            case .redirect(let next):
                currentURL = next
            case .completed(let result):
                return result
            }
        }

        throw ImageError.downloadFailed("Exceeded redirect limit of \(Self.maxRedirects)")
    }

    /// Streams a 200 response's body into `key`, hashing and size-capping it as
    /// it goes. Runs while the guarded connection is still open.
    private func streamBody(
        of response: HTTPClientResponse,
        to key: String,
        in store: any ImageObjectStore,
        validateDisk: Bool,
        beforePublish: @escaping @Sendable () async throws -> Void,
        onProgress: @escaping @Sendable (Int) async throws -> Void
    ) async throws -> DownloadResult {
        // Get expected content length if available
        let expectedLength = response.headers.first(name: "content-length").flatMap(Int64.init)

        // Reject an over-large download up front when the server declares its
        // size, before writing a single byte.
        if let expectedLength, expectedLength > Self.maxDownloadBytes {
            throw ImageError.downloadFailed(
                "Download exceeds the maximum allowed size of \(Self.maxDownloadBytes) bytes")
        }

        let writer = try await store.openWriter(key: key)

        var hasher = SHA256Hasher()
        var totalBytesWritten: Int64 = 0
        var lastProgressUpdate: Int64 = 0
        var headerBytes: [UInt8] = []

        do {
            // Stream the response body into the store
            for try await buffer in response.body {
                try Task.checkCancellation()

                var mutableBuffer = buffer
                guard let bytes = mutableBuffer.readBytes(length: buffer.readableBytes) else {
                    continue
                }

                if headerBytes.count < ImageValidationService.headerProbeLength {
                    headerBytes.append(
                        contentsOf: bytes.prefix(
                            ImageValidationService.headerProbeLength - headerBytes.count))
                }

                try await writer.write(buffer)

                // Update hasher
                hasher.update(data: Data(bytes))

                totalBytesWritten += Int64(bytes.count)

                // Enforce the ceiling for servers that under-declare or omit
                // `content-length` (chunked/endless streams).
                if totalBytesWritten > Self.maxDownloadBytes {
                    throw ImageError.downloadFailed(
                        "Download exceeds the maximum allowed size of \(Self.maxDownloadBytes) bytes")
                }

                // Update progress periodically
                if totalBytesWritten - lastProgressUpdate >= progressUpdateInterval {
                    lastProgressUpdate = totalBytesWritten

                    let progress: Int
                    if let expected = expectedLength, expected > 0 {
                        progress = min(99, Int((Double(totalBytesWritten) / Double(expected)) * 100))
                    } else {
                        // Unknown size, show bytes downloaded
                        progress = min(99, Int(Double(totalBytesWritten) / Double(1024 * 1024 * 1024) * 100))
                    }

                    try await onProgress(progress)
                }
            }

            if validateDisk { try ImageValidationService.validateImport(headerBytes: headerBytes) }
            // The last point at which a superseded worker can still back out
            // without making any bytes visible.
            try await beforePublish()
            try await writer.finish()
        } catch {
            // A partial object must never become visible at the real key: an
            // agent fetching it would fail checksum verification at best.
            await writer.abort()
            throw error
        }

        let checksum = hasher.finalize()
        let format = ImageValidationService.detectFormat(fromHeader: headerBytes)

        return (totalBytesWritten, checksum, format, headerBytes)
    }

}

// MARK: - SHA256 Hasher Helper

/// A simple wrapper for streaming SHA256 computation using swift-crypto
private struct SHA256Hasher {
    private var hasher: Crypto.SHA256

    init() {
        hasher = Crypto.SHA256()
    }

    mutating func update(data: Data) {
        hasher.update(data: data)
    }

    mutating func finalize() -> String {
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Application Extension

extension Application {
    private struct ImageFetchServiceKey: StorageKey, LockKey {
        typealias Value = ImageFetchServiceProtocol
    }

    var imageFetchService: ImageFetchServiceProtocol {
        get {
            lazyService(ImageFetchServiceKey.self) { ImageFetchService(app: self) }
        }
        set {
            setService(ImageFetchServiceKey.self, to: newValue)
        }
    }
}

// MARK: - Request Extension

extension Request {
    var imageFetchService: ImageFetchServiceProtocol {
        application.imageFetchService
    }
}
