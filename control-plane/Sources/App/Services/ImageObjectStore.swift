import Crypto
import Foundation
import NIOCore
import Vapor

/// Where the control plane keeps image bytes.
///
/// Object keys are the relative paths the database stores in
/// `ImageArtifact.storagePath` (see `ImageObjectKey`), so switching backends
/// needs no database representation change — only movement of the bytes
/// themselves.
///
/// Agents never talk to a store directly. They fetch through the control
/// plane's `/download` route, which is what lets that route's authentication
/// change independently of where the bytes live (agent SVID mTLS since issue
/// #493, HMAC-signed URLs before it).
protocol ImageObjectStore: Sendable {
    /// Opens a streaming writer. Callers must `finish()` on success or
    /// `abort()` on failure; an unfinished write leaves no visible object.
    func openWriter(key: String) async throws -> any ImageObjectWriter

    func delete(key: String) async throws

    /// Deletes every object under a key prefix — used when an image is deleted
    /// and all of its artifacts go with it.
    func deletePrefix(_ prefix: String) async throws

    func exists(key: String) async throws -> Bool

    func size(key: String) async throws -> Int64

    /// Builds a download response for `key`, honouring a `Range` request header
    /// as `ByteRangeRequest.requested` reads it.
    ///
    /// Implementations must NOT set `Content-Length` themselves. See
    /// `FilesystemImageObjectStore.stream` for the incident this rule comes from.
    func stream(key: String, filename: String, on req: Request) async throws -> Response
}

/// A streaming sink for one object.
///
/// Deliberately not `AnyObject`-constrained to a class hierarchy: the S3
/// implementation holds multipart-upload state, the filesystem one holds a file
/// descriptor, and neither should leak into the protocol.
protocol ImageObjectWriter: Sendable {
    /// Appends bytes. Backends may buffer internally (S3 parts have a 5 MiB
    /// minimum), so bytes are not necessarily durable until `finish()`.
    func write(_ buffer: ByteBuffer) async throws

    /// Publishes the object. After this returns, the key is readable. Repeated
    /// calls are idempotent; writing after this point must fail.
    func finish() async throws

    /// Discards everything written so far. Must not throw — it runs on the
    /// failure path, where a second error would mask the first. Repeated calls
    /// are idempotent and must not remove an object already published by
    /// `finish()`.
    func abort() async
}

extension ImageObjectStore {
    /// Writes a request body to `key` as it arrives. The size and the lowercase
    /// hex SHA-256 are those of the bytes stored, whatever the sender says. A
    /// body that is empty, too long or cut short leaves no object.
    func receive(
        _ body: RequestBodyChunks, key: String, maximumBytes: Int64
    ) async throws -> (size: Int64, sha256: String) {
        let writer = try await openWriter(key: key)
        var hasher = SHA256()
        var size: Int64 = 0
        do {
            for try await chunk in body {
                try Task.checkCancellation()
                size += Int64(chunk.readableBytes)
                guard size <= maximumBytes else {
                    throw Abort(
                        .payloadTooLarge,
                        reason: "Artifact exceeds the maximum allowed size of \(maximumBytes) bytes")
                }
                hasher.update(data: chunk.readableBytesView)
                try await writer.write(chunk)
            }
            guard size > 0 else {
                throw Abort(.badRequest, reason: "Artifact upload carried no bytes")
            }
            try await writer.finish()
        } catch {
            await writer.abort()
            throw error
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

// MARK: - Key construction

enum ImageObjectKey {
    /// `{projectId}/{imageId}/{kind}/{objectId}/{filename}` — one write of a
    /// typed artifact. The kind segment keeps artifacts of different kinds
    /// from colliding on filename (a `rootfs` and a `disk-image` may both be
    /// called `disk.img`).
    ///
    /// `objectId` is fresh for every upload and every fetch attempt, so no two
    /// writers ever share a key (STR-368). Replacing an artifact, or a stale
    /// fetch worker finishing late, can therefore only ever produce bytes at a
    /// key the current row does not name — never overwrite the bytes it does.
    /// Rows written before this layout keep their recorded
    /// `{projectId}/{imageId}/{kind}/{filename}` key; nothing derives a key
    /// from a row, so both layouts coexist.
    static func artifact(
        projectId: UUID, imageId: UUID, kind: String, objectId: UUID, filename: String
    ) -> String {
        "\(projectId)/\(imageId)/\(kind)/\(objectId)/\(filename)"
    }

    /// Every object belonging to one image.
    static func imagePrefix(projectId: UUID, imageId: UUID) -> String {
        "\(projectId)/\(imageId)"
    }
}

// MARK: - Range requests

/// A parsed single-range `Range: bytes=...` header.
///
/// Only the single-range forms are understood. Multi-range requests
/// (`bytes=0-99,200-299`) would need a `multipart/byteranges` body; no agent
/// issues them, so they're treated as absent and answered with the full object.
struct ByteRangeRequest: Equatable {
    /// Inclusive first byte.
    var start: Int64
    /// Inclusive last byte, or nil for "to the end".
    var end: Int64?

    /// The range `req` asks for, as `parse` reads it. A `Range` header means
    /// something only on a GET, and GET routes answer HEAD requests too.
    static func requested(by req: Request, totalSize: Int64) throws -> ByteRangeRequest? {
        guard req.method == .GET else { return nil }
        return try parse(req.headers.first(name: .range), totalSize: totalSize)
    }

    /// Parses `bytes=start-end`, `bytes=start-`, or `bytes=-suffixLength`
    /// against a known total size. Returns nil when the header is absent or
    /// malformed — callers then serve the whole object. Throws a 416 carrying
    /// the total size when the range is valid but selects no byte, as when a
    /// client resumes an object it already has in full.
    static func parse(_ header: String?, totalSize: Int64) throws -> ByteRangeRequest? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        // Range units are case-insensitive.
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }

        let spec = String(trimmed.dropFirst("bytes=".count))
        // Multi-range: not supported, fall back to the whole object.
        guard !spec.contains(",") else { return nil }

        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let firstText = String(parts[0])
        let lastText = String(parts[1])

        if firstText.isEmpty {
            // Suffix form: the last N bytes.
            guard let suffix = Int64(lastText), suffix >= 0 else { return nil }
            guard suffix > 0, totalSize > 0 else { throw unsatisfiable(totalSize: totalSize) }
            let length = min(suffix, totalSize)
            return ByteRangeRequest(start: totalSize - length, end: totalSize - 1)
        }

        guard let start = Int64(firstText), start >= 0 else { return nil }
        var end = totalSize - 1
        if !lastText.isEmpty {
            guard let requestedEnd = Int64(lastText), requestedEnd >= start else { return nil }
            end = min(requestedEnd, end)
        }
        guard start < totalSize else { throw unsatisfiable(totalSize: totalSize) }
        return ByteRangeRequest(start: start, end: end)
    }

    private static func unsatisfiable(totalSize: Int64) -> Abort {
        Abort(
            .rangeNotSatisfiable,
            headers: ["Content-Range": "bytes */\(totalSize)"],
            reason: "The requested range is outside the \(totalSize)-byte file")
    }

    /// The `bytes=` value to forward to an upstream that speaks HTTP ranges.
    var headerValue: String {
        if let end {
            return "bytes=\(start)-\(end)"
        }
        return "bytes=\(start)-"
    }

    func contentRangeValue(totalSize: Int64) -> String {
        "bytes \(start)-\(end ?? totalSize - 1)/\(totalSize)"
    }
}

// MARK: - Application wiring

extension Application {
    private struct ImageObjectStoreKey: StorageKey, LockKey {
        typealias Value = any ImageObjectStore
    }

    /// The configured image store.
    ///
    /// Defaults to the filesystem backend so existing deployments keep working
    /// untouched; object storage is opt-in via `IMAGE_STORAGE_BACKEND=s3`.
    /// Tests assign a store directly instead of mutating the process
    /// environment, which is unsafe while parallel tests read it (setenv racing
    /// getenv from another thread segfaults on glibc).
    var imageObjectStore: any ImageObjectStore {
        get {
            lazyService(ImageObjectStoreKey.self) {
                FilesystemImageObjectStore(rootPath: FilesystemImageObjectStore.defaultRootPath)
            }
        }
        set {
            setService(ImageObjectStoreKey.self, to: newValue)
        }
    }
}
