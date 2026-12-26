import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import StratoShared
import Vapor

/// A stream to a sandbox that a transfer can give up. ``SandboxStream`` outside
/// of tests.
protocol SandboxByteStream: ByteDuplex {
    /// Harmless after the stream has ended.
    func close() async
}

extension SandboxStream: SandboxByteStream {}

/// Bounds on one file transfer to or from a sandbox.
struct SandboxFileTransferLimits: Sendable {
    /// Bytes in the request or response body.
    var maxBytes: Int
    /// Longest pause without a byte moving in either direction.
    var idle: Duration = .seconds(60)
    var total: Duration = .seconds(30 * 60)
    /// Transfers at once per sandbox and control-plane replica. Each one is a
    /// process in a guest that may have very little memory.
    static let concurrentPerSandbox = 8
}

/// Carries one file or directory over a stream to a sandbox (STR-314). See
/// ``SandboxFileTransferReply`` for what the sandbox sends.
struct SandboxFileTransfer: Sendable {
    struct Upload: Equatable, Sendable {
        let sizeBytes: Int
        let sha256: String
        let entries: Int
    }

    struct Download: Sendable {
        let isArchive: Bool
        /// Bytes that will follow. Known for most single files only.
        let sizeBytes: Int?
        let mode: UInt32
        /// What came with the reply.
        fileprivate let first: Data
    }

    private let stream: any SandboxByteStream
    private let limits: SandboxFileTransferLimits
    private let started = ContinuousClock.now
    private let lastProgress = NIOLockedValueBox(ContinuousClock.now)

    init(_ stream: any SandboxByteStream, limits: SandboxFileTransferLimits) {
        self.stream = stream
        self.limits = limits
    }

    // MARK: To the sandbox

    private enum UploadEvent: Sendable {
        case sent(size: Int, sha256: String)
        case reply(SandboxFileTransferReply)
    }

    /// Sends `body`, and returns once the sandbox has it all in place.
    func upload<Body: AsyncSequence & Sendable>(_ body: Body) async throws -> Upload where Body.Element == ByteBuffer {
        try await watched {
            try await withThrowingTaskGroup(of: UploadEvent.self) { group in
                defer { group.cancelAll() }
                group.addTask {
                    let (size, sha256) = try await send(body)
                    return .sent(size: size, sha256: sha256)
                }
                // The sandbox may refuse at any time, so this can't wait until
                // everything is sent.
                group.addTask { .reply(try await readReply().reply) }

                var sent: (size: Int, sha256: String)?
                var entries: UInt64?
                for try await event in group {
                    switch event {
                    case .sent(let size, let sha256): sent = (size, sha256)
                    case .reply(.stored(let count)): entries = count
                    case .reply(.failed(let failure, let message)): throw Self.abort(for: failure, message)
                    case .reply(.content): throw Self.brokenReply
                    }
                }
                guard let sent, let entries else { throw Self.brokenReply }
                return Upload(sizeBytes: sent.size, sha256: sent.sha256, entries: Int(clamping: entries))
            }
        }
    }

    private func send<Body: AsyncSequence>(_ body: Body) async throws -> (Int, String)
    where Body.Element == ByteBuffer {
        var hasher = SHA256()
        var size = 0
        for try await chunk in body {
            size += chunk.readableBytes
            guard size <= limits.maxBytes else { throw tooLarge }
            let data = Data(chunk.readableBytesView)
            hasher.update(data: data)
            noteProgress()
            try await stream.write(data)
            noteProgress()
        }
        // An iteration that was cancelled ends like one that is complete.
        try Task.checkCancellation()
        try await stream.endWriting()
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    // MARK: From the sandbox

    /// Waits for the sandbox to say what it is about to send.
    func startDownload() async throws -> Download {
        try await watched {
            try await stream.endWriting()
            let (reply, first) = try await readReply()
            switch reply {
            case .content(let isArchive, let size, let mode):
                let size = size.map(Int.init(clamping:))
                if let size, size > limits.maxBytes { throw tooLarge }
                return Download(isArchive: isArchive, sizeBytes: isArchive ? nil : size, mode: mode, first: first)
            case .failed(let failure, let message): throw Self.abort(for: failure, message)
            case .stored: throw Self.brokenReply
            }
        }
    }

    /// Passes the contents to `write`, in order. If this throws, what was
    /// passed on is incomplete.
    ///
    /// - Parameter abandon: Must make a `write` that is stuck return.
    func copy(
        _ download: Download, abandon: @escaping @Sendable (any Error) async -> Void,
        to write: @escaping @Sendable (ByteBuffer) async throws -> Void
    ) async throws {
        try await watched(abandon: abandon) {
            var size = 0
            var next: Data? = download.first
            while let data = next {
                size += data.count
                guard size <= limits.maxBytes else { throw tooLarge }
                noteProgress()
                if !data.isEmpty { try await write(ByteBuffer(bytes: data)) }
                noteProgress()
                next = try await stream.read()
            }
            if let expected = download.sizeBytes, size != expected { throw Self.brokenReply }
        }
    }

    /// The reply, and what followed it in the same bytes.
    private func readReply() async throws -> (reply: SandboxFileTransferReply, rest: Data) {
        var received = Data()
        while true {
            if let newline = received.firstIndex(of: 0x0A) {
                guard let reply = SandboxFileTransferReply(line: received[..<newline]) else { throw Self.brokenReply }
                return (reply, Data(received[received.index(after: newline)...]))
            }
            guard received.count <= SandboxFileTransferReply.maxLineBytes, let data = try await stream.read() else {
                throw Self.brokenReply
            }
            noteProgress()
            received.append(data)
        }
    }

    // MARK: Time limits

    private func noteProgress() {
        lastProgress.withLockedValue { $0 = .now }
    }

    /// Runs `body` until it is done or has stopped getting anywhere.
    private func watched<T: Sendable>(
        abandon: @escaping @Sendable (any Error) async -> Void = { _ in },
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await body() }
            group.addTask {
                while true {
                    let now = ContinuousClock.now
                    let idleEnd = lastProgress.withLockedValue { $0 } + limits.idle
                    let end = min(idleEnd, started + limits.total)
                    guard end > now else {
                        let error = Abort(
                            .gatewayTimeout,
                            reason: idleEnd <= now
                                ? "The transfer stopped: no data moved for \(limits.idle.components.seconds) seconds"
                                : "The transfer took longer than \(limits.total.components.seconds / 60) minutes")
                        await abandon(error)
                        throw error
                    }
                    try await Task.sleep(until: end, clock: .continuous)
                }
            }
            return try await group.next()!
        }
    }

    // MARK: Errors

    private var tooLarge: Abort {
        Self.tooLarge(limits)
    }

    static func tooLarge(_ limits: SandboxFileTransferLimits) -> Abort {
        Abort(.payloadTooLarge, reason: "A transfer can have at most \(limits.maxBytes) bytes")
    }

    private static let brokenReply = Abort(
        .badGateway, reason: "The sandbox ended the transfer without a usable answer")

    private static func abort(for failure: SandboxFileTransferReply.Failure, _ message: String) -> Abort {
        let status: HTTPResponseStatus =
            switch failure {
            case .invalidPath: .badRequest
            case .notFound: .notFound
            case .permissionDenied: .forbidden
            case .conflict: .conflict
            case .invalidArchive: .unprocessableEntity
            case .noSpace: .insufficientStorage
            case .unavailable: .serviceUnavailable
            case .failed: .badGateway
            }
        return Abort(status, reason: message.isEmpty ? "The sandbox could not complete the transfer" : message)
    }
}
