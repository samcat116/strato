import Fluent
import Foundation
import NIOConcurrencyHelpers
import StratoShared
import Vapor

/// Files in and out of a running sandbox (STR-314), registered by
/// `SandboxController.boot`.
extension SandboxController {
    private struct FileQuery: Content {
        var path: String?
        var mode: String?
    }

    /// PUT /api/sandboxes/:sandboxID/files?path=/absolute/path
    ///
    /// Stores the request body as one file, or unpacks it into a directory if
    /// it is a tar archive (`Content-Type: application/x-tar`).
    func uploadFiles(req: Request) async throws -> Response {
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:exec")
        let query = try req.query.decode(FileQuery.self)
        let path = try Self.filePath(query)
        let isArchive =
            req.headers.contentType.map { $0 == HTTPMediaType(type: "application", subType: "x-tar") } ?? false
        let mode = try query.mode.map(Self.fileMode)
        guard mode == nil || !isArchive else {
            throw Abort(.badRequest, reason: "'mode' applies to a single file. An archive has its own modes.")
        }
        let limits = req.application.sandboxFileTransferLimits
        if let declared = req.headers.first(name: .contentLength).flatMap(Int.init), declared > limits.maxBytes {
            throw SandboxFileTransfer.tooLarge(limits)
        }

        let stream = try await openFileStream(
            to: .writeFiles(path: path, archive: isArchive, mode: mode), in: sandbox, req: req)
        let upload: SandboxFileTransfer.Upload
        do {
            upload = try await SandboxFileTransfer(stream, limits: limits).upload(req.bodyChunks)
        } catch {
            await stream.close()
            throw Self.transferFailure(error)
        }
        await stream.close()
        return try await SandboxFileUploadResponse(
            path: path, type: isArchive ? .directory : .file, sizeBytes: upload.sizeBytes, sha256: upload.sha256,
            entries: upload.entries
        ).encodeResponse(for: req)
    }

    /// GET /api/sandboxes/:sandboxID/files?path=/absolute/path
    ///
    /// Answers with the file's bytes, or with a tar archive of a directory's
    /// contents. The sandbox is asked before the answer starts, so whatever it
    /// can object to beforehand has a proper status. A transfer that breaks
    /// later ends the connection early. Not every HTTP client reports that for an
    /// answer without a length (#2172), so files have one if at all possible, and
    /// an archive only gets its end once the sandbox has sent everything.
    func downloadFiles(req: Request) async throws -> Response {
        // It wakes a suspended sandbox, which a page in a preview must not do
        // with its visitor's session.
        try CrossOriginRequestMiddleware(configuration: req.controlPlaneConfiguration).requireOwnPage(req)
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:exec")
        let path = try Self.filePath(try req.query.decode(FileQuery.self))
        let stream = try await openFileStream(to: .readFiles(path: path), in: sandbox, req: req)
        let transfer = SandboxFileTransfer(stream, limits: req.application.sandboxFileTransferLimits)
        let download: SandboxFileTransfer.Download
        do {
            download = try await transfer.startDownload()
        } catch {
            await stream.close()
            throw Self.transferFailure(error)
        }

        let response = Response(status: .ok)
        response.headers.contentType =
            download.isArchive ? HTTPMediaType(type: "application", subType: "x-tar") : .binary
        response.headers.replaceOrAdd(name: "X-File-Mode", value: String(format: "%04o", download.mode))
        // The contents are the workload's. A browser must never show them as a
        // page of this site.
        response.headers.replaceOrAdd(name: .contentDisposition, value: "attachment")
        response.headers.replaceOrAdd(name: .xContentTypeOptions, value: "nosniff")
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        let logger = req.logger
        response.body = Response.Body(
            asyncStream: { writer in
                do {
                    try await transfer.copy(download) { error in
                        try? await writer.write(.error(error))
                    } to: { buffer in
                        try await writer.write(.buffer(buffer))
                    }
                    await stream.close()
                    try await writer.write(.end)
                } catch {
                    await stream.close()
                    logger.info("A download from a sandbox was cut short: \(error.localizedDescription)")
                    try? await writer.write(.error(error))
                    throw error
                }
            }, count: download.sizeBytes ?? -1)
        // The answer to HEAD has no body, so nothing would run the closure above,
        // and the stream would stay open and keep the sandbox awake.
        if req.method == .HEAD { await stream.close() }
        return response
    }

    // MARK: - Reaching the sandbox

    private func openFileStream(
        to target: SandboxStreamTarget, in sandbox: Sandbox, req: Request
    ) async throws -> any SandboxByteStream {
        try await Self.requireReady(sandbox, req: req)
        let slot = try req.application.sandboxFileTransferSlots.take(for: sandbox.requireID())
        do {
            let stream = try await req.application.openSandboxFileStream(sandbox.requireID(), target)
            return LimitedSandboxStream(stream: stream, slot: slot)
        } catch {
            slot.release()
            throw Self.transferFailure(error)
        }
    }

    /// A sandbox on its way up is worth waiting for, which `503` with
    /// `Retry-After` says to clients that can retry, such as `curl --retry`. A
    /// suspended one is woken, as by exec. Exec's `202` would not do here: a
    /// download would look like it had worked.
    private static func requireReady(_ sandbox: Sandbox, req: Request) async throws {
        func comeBack(_ reason: String) -> Abort {
            Abort(.serviceUnavailable, headers: ["Retry-After": "2"], reason: reason)
        }
        if sandbox.desiredStatus == .suspended {
            _ = try await req.resourceMutation.accept(
                .boot, on: sandbox, actor: try req.requireMutationActor(), dispatch: .stateSync,
                on: req.db, app: req.application
            ) { @Sendable db in
                try await SandboxSuspensionService.admitWake(sandbox, on: db)
                sandbox.setDesiredStatus(.running)
            }
            throw comeBack("The sandbox was suspended and is waking up. Try again in a moment.")
        }
        guard sandbox.desiredStatus == .running, sandbox.failedGeneration != sandbox.generation else {
            throw Abort(
                .conflict,
                reason: "The sandbox must be running. Current state: \(sandbox.status.protocolValue)")
        }
        guard sandbox.isRunning, sandbox.generation == sandbox.observedGeneration else {
            throw comeBack("The sandbox is starting. Try again in a moment.")
        }
    }

    private static func transferFailure(_ error: any Error) -> any Error {
        guard let error = error as? SandboxStreamError else { return error }
        let status: HTTPResponseStatus =
            switch error.reason {
            case .unavailable: .serviceUnavailable
            case .unsupported: .notImplemented
            default: .badGateway
            }
        return Abort(status, reason: error.localizedDescription)
    }

    // MARK: - Request parts

    private static func filePath(_ query: FileQuery) throws -> String {
        guard let path = query.path, path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0) else {
            throw Abort(.badRequest, reason: "'path' must be an absolute path in the sandbox")
        }
        return path
    }

    private static func fileMode(_ text: String) throws -> UInt32 {
        guard let mode = UInt32(text, radix: 8), mode <= 0o777 else {
            throw Abort(.badRequest, reason: "'mode' must be octal permission bits, such as 0644 or 755")
        }
        return mode
    }
}

struct SandboxFileUploadResponse: Content, Equatable {
    enum Kind: String, Codable {
        case file, directory
    }

    let path: String
    let type: Kind
    /// Bytes of the request body, and their SHA-256.
    let sizeBytes: Int
    let sha256: String
    /// Files, directories and links the upload made.
    let entries: Int
}

// MARK: - Limits

/// Counts the transfers of each sandbox on this replica.
final class SandboxFileTransferSlots: Sendable {
    private let taken = NIOLockedValueBox<[UUID: Int]>([:])

    final class Slot: Sendable {
        private let onRelease: NIOLockedValueBox<(@Sendable () -> Void)?>

        fileprivate init(onRelease: @escaping @Sendable () -> Void) {
            self.onRelease = .init(onRelease)
        }

        /// Harmless when repeated.
        func release() {
            onRelease.withLockedValue { action in
                defer { action = nil }
                return action
            }?()
        }
    }

    func take(for sandboxID: UUID) throws -> Slot {
        let limit = SandboxFileTransferLimits.concurrentPerSandbox
        try taken.withLockedValue { taken in
            guard taken[sandboxID, default: 0] < limit else {
                throw Abort(
                    .tooManyRequests, headers: ["Retry-After": "2"],
                    reason: "The sandbox already has \(limit) file transfers running")
            }
            taken[sandboxID, default: 0] += 1
        }
        return Slot { [taken] in
            taken.withLockedValue { taken in
                let left = taken[sandboxID, default: 1] - 1
                taken[sandboxID] = left > 0 ? left : nil
            }
        }
    }
}

private struct LimitedSandboxStream: SandboxByteStream {
    let stream: any SandboxByteStream
    let slot: SandboxFileTransferSlots.Slot

    func read() async throws -> Data? { try await stream.read() }
    func write(_ data: Data) async throws { try await stream.write(data) }
    func endWriting() async throws { try await stream.endWriting() }
    func close() async {
        await stream.close()
        slot.release()
    }
}

extension Application {
    typealias SandboxFileStreamOpener =
        @Sendable (_ sandboxID: UUID, SandboxStreamTarget) async throws -> any SandboxByteStream

    private struct SandboxFileTransferSlotsKey: StorageKey, LockKey {
        typealias Value = SandboxFileTransferSlots
    }

    private struct SandboxFileStreamOpenerKey: StorageKey {
        typealias Value = SandboxFileStreamOpener
    }

    private struct SandboxFileTransferLimitsKey: StorageKey {
        typealias Value = SandboxFileTransferLimits
    }

    var sandboxFileTransferSlots: SandboxFileTransferSlots {
        lazyService(SandboxFileTransferSlotsKey.self) { SandboxFileTransferSlots() }
    }

    /// Tests set tighter ones.
    var sandboxFileTransferLimits: SandboxFileTransferLimits {
        get {
            storage[SandboxFileTransferLimitsKey.self]
                ?? SandboxFileTransferLimits(
                    maxBytes: controlPlaneConfiguration.int(.sandboxFileTransferMaxBytes))
        }
        set { storage[SandboxFileTransferLimitsKey.self] = newValue }
    }

    /// Tests put a stand-in for the sandbox here.
    var openSandboxFileStream: SandboxFileStreamOpener {
        get {
            storage[SandboxFileStreamOpenerKey.self]
                ?? { try await self.sandboxStreams.open(sandboxID: $0, target: $1) }
        }
        set { storage[SandboxFileStreamOpenerKey.self] = newValue }
    }
}
