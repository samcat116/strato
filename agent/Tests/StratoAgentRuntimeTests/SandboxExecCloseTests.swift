#if os(Linux)
import Foundation
import Logging
import NIOCore
import NIOPosix
import StratoAgentCore
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentRuntime
@testable import SwiftFirecracker

@Suite("Closing a sandbox exec session")
struct SandboxExecCloseTests {
    @Test("What the guest had already sent is reported before the close is done", arguments: [true, false])
    func closeWaitsForTheReader(commandHadEnded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var lines = [#"{"type":"output","nonce":"n","stream":"stdout","data":"aGk="}"#]
        if commandHadEnded { lines.append(#"{"type":"exec_exit","nonce":"n","exit_code":3}"#) }
        let socket = root.path + "/guest.sock"
        let guest = try await Self.serveGuest(at: socket, lines: lines)
        let runtime = try Self.makeRuntime(root: root)
        let connection = try await VsockConnection.connect(
            udsPath: socket, port: 1024, timeout: 5, logger: Logger(label: "exec-close-test"))

        // The reader has the output in hand and is held up before reporting it.
        let log = Mutex<[String]>([])
        let (reading, readingContinuation) = AsyncStream.makeStream(of: Void.self)
        let hold = DispatchSemaphore(value: 0)
        await runtime.adoptExecForTest(sessionId: "session", connection: connection) { event in
            switch event {
            case .output(_, let data):
                readingContinuation.yield()
                hold.wait()
                log.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            case .exited(let code): log.withLock { $0.append("exited \(code)") }
            case .started, .closed: log.withLock { $0.append("\(event)") }
            }
        }
        for await _ in reading { break }

        let close = Task {
            await runtime.closeExec(sessionId: "session")
            log.withLock { $0.append("close done") }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.withLock { $0 }.isEmpty)
        hold.signal()
        await close.value

        #expect(log.withLock { $0 } == (commandHadEnded ? ["hi", "exited 3", "close done"] : ["hi", "close done"]))
        #expect(await runtime.execSessions.isEmpty)
        try await guest.close()
    }

    /// A Firecracker vsock socket whose guest sends `lines` at once and then
    /// keeps the connection open.
    private static func serveGuest(at path: String, lines: [String]) async throws -> any Channel {
        let reply = "OK 1024\n" + lines.map { $0 + "\n" }.joined()
        return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReplyOnce(reply: reply))
                }
            }
            .bind(unixDomainSocketPath: path).get()
    }

    private final class ReplyOnce: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private var reply: String?

        init(reply: String) { self.reply = reply }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard let reply else { return }
            self.reply = nil
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply)), promise: nil)
        }
    }

    private static func makeRuntime(root: URL) throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "exec-close-test")
        let binary = root.path + "/missing-firecracker"
        let sockets = root.path + "/sockets"
        return try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(firecrackerBinaryPath: binary, socketDirectory: sockets, logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: root.path + "/images"),
            socketDirectory: sockets, sandboxStoragePath: root.path, guestImagePath: root.path + "/missing-kernel",
            firecrackerBinaryPath: binary,
            jailer: SandboxJailerConfig(
                jailerBinaryPath: root.path + "/missing-jailer", chrootBaseDir: root.path + "/jails", uidBase: 100000),
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: 100000), legacyJailerUIDBase: 100000,
            jailNewSandboxes: true, warmStartEnabled: false)
    }
}

extension FirecrackerSandboxRuntime {
    /// Register a session whose guest already confirmed the start.
    fileprivate func adoptExecForTest(
        sessionId: String, connection: VsockConnection, events: @escaping @Sendable (SandboxExecEvent) -> Void
    ) {
        var session = ExecSession(sandboxId: "sandbox", connection: connection, events: events, reader: nil)
        session.reader = Task.detached { [weak self, logger] in
            await Self.runExecReader(
                sessionId: sessionId, connection: connection, events: events, runtime: self, logger: logger)
        }
        execSessions[sessionId] = session
    }
}
#endif
