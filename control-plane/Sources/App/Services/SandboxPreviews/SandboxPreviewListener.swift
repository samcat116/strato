import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import StratoShared
import Vapor

/// The HTTP server for previews. It serves one request per connection: it
/// rewrites the head, then copies bytes both ways until the response is over.
actor SandboxPreviewListener {
    static let maxConnections = 1024
    static let headTimeout: TimeAmount = .seconds(30)
    /// How long a client may take to fetch what is left of a response.
    static let closeTimeout: TimeAmount = .seconds(30)

    let localAddress: SocketAddress?
    private let previews: SandboxPreviews
    private let serving: Task<Void, Never>

    private init(previews: SandboxPreviews, localAddress: SocketAddress?, serving: Task<Void, Never>) {
        self.previews = previews
        self.localAddress = localAddress
        self.serving = serving
    }

    static func start(
        _ previews: SandboxPreviews, host: String, port: Int, on group: any EventLoopGroup, logger: Logger
    ) async throws -> SandboxPreviewListener {
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 256)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            // Notices clients that have disappeared while a response is quiet.
            .childChannelOption(.socketOption(.so_keepalive), value: 1)
            .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
            .bind(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture { try AcceptedPreviewConnection(wrapping: channel) }
            }
        let open = NIOLockedValueBox(0)
        let serving = Task {
            do {
                try await server.executeThenClose { connections in
                    await withDiscardingTaskGroup { group in
                        do {
                            for try await connection in connections {
                                let isAdmitted = open.withLockedValue { count in
                                    count += 1
                                    return count <= maxConnections
                                }
                                group.addTask {
                                    defer { open.withLockedValue { $0 -= 1 } }
                                    await serve(connection, previews, isAdmitted: isAdmitted)
                                }
                            }
                        } catch {
                            logger.error("The preview listener stopped: \(String(reflecting: error))")
                        }
                    }
                }
            } catch {
                logger.debug("The preview listener did not close cleanly: \(error)")
            }
        }
        return SandboxPreviewListener(
            previews: previews, localAddress: server.channel.localAddress, serving: serving)
    }

    func stop() async {
        await previews.close()
        serving.cancel()
        await serving.value
    }

    private static func serve(
        _ accepted: AcceptedPreviewConnection, _ previews: SandboxPreviews, isAdmitted: Bool
    ) async {
        guard let connection = accepted.claim() else { return }
        // An error here means that the client is gone, which is no news.
        try? await connection.executeThenClose { inbound, outbound in
            guard isAdmitted else { return }
            let exchange = SandboxPreviewExchange(previews: previews, channel: connection.channel, client: outbound)
            await exchange.run(reading: ClientBytes(inbound.makeAsyncIterator()))
        }
    }
}

/// NIO traps when an async channel is released unused, which is what happens to
/// a connection accepted just as the listener stops. This closes it instead.
private final class AcceptedPreviewConnection: Sendable {
    typealias Connection = NIOAsyncChannel<ByteBuffer, ByteBuffer>
    private let unclaimed: NIOLockedValueBox<Connection?>

    /// Call on the channel's event loop.
    init(wrapping channel: any Channel) throws {
        unclaimed = NIOLockedValueBox(
            try Connection(
                wrappingChannelSynchronously: channel, configuration: .init(isOutboundHalfClosureEnabled: true)))
    }

    /// The connection, once. The caller has to run `executeThenClose` on it.
    func claim() -> Connection? {
        unclaimed.withLockedValue { connection in
            defer { connection = nil }
            return connection
        }
    }

    deinit {
        guard let connection = claim() else { return }
        Task { try? await connection.executeThenClose { _, _ in } }
    }
}

/// What a client sends.
///
/// Safety: `NIOAsyncChannelInboundStream` allows one iterator and does not make
/// it `Sendable`. Only the task that serves the connection reads from this.
private final class ClientBytes: @unchecked Sendable {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator

    init(_ iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator) { self.iterator = iterator }

    /// `nil` once the client has closed the connection, however it did that.
    func next() async -> ByteBuffer? { (try? await iterator.next()) ?? nil }

    func drain() async { while await next() != nil {} }
}

/// One request and its response.
private struct SandboxPreviewExchange: Sendable {
    let previews: SandboxPreviews
    let channel: any Channel
    let client: NIOAsyncChannelOutboundWriter<ByteBuffer>

    func run(reading fromClient: ClientBytes) async {
        var buffer = ByteBuffer()
        var head: HTTPMessageHead?
        let timeout = closeChannel(in: SandboxPreviewListener.headTimeout)
        defer { timeout.cancel() }
        do {
            while head == nil {
                head = try HTTPMessageHead.read(from: &buffer)
                guard head == nil else { break }
                guard var more = await fromClient.next() else { return }
                buffer.writeBuffer(&more)
            }
        } catch {
            await reply(SandboxPreviewPage.badRequest.response(to: nil))
            return await fromClient.drain()
        }
        timeout.cancel()
        guard let head else { return }

        switch await previews.answer(head) {
        case .reply(let response):
            await reply(response)
            await fromClient.drain()
        case .forward(let rewriting, let pass):
            do {
                let expiry = Task {
                    try await previews.access.lapse(of: pass)
                    channel.close(promise: nil)
                }
                defer { expiry.cancel() }
                try await previews.withStream(to: rewriting.target) { stream in
                    await forward(head, rest: buffer, of: fromClient, to: stream, rewriting)
                }
            } catch {
                await reply(previews.page(for: error, target: rewriting.target).response(to: head))
                await fromClient.drain()
            }
        }
    }

    private func forward(
        _ head: HTTPMessageHead, rest: ByteBuffer, of fromClient: ClientBytes, to stream: SandboxStream,
        _ rewriting: SandboxPreviewRewriting
    ) async {
        // A client that leaves is noticed even while a server that takes
        // nothing holds up `send`.
        channel.closeFuture.whenComplete { _ in Task { await stream.close() } }
        let response = Task { await self.respond(from: stream, to: head, rewriting) }
        var isListening = true
        func send(_ bytes: ByteBuffer) async {
            guard isListening, bytes.readableBytes > 0 else { return }
            do {
                try await stream.write(Data(bytes.readableBytesView))
            } catch {
                // A server may answer without reading everything, so the
                // response decides when this is over.
                isListening = false
            }
        }
        await send(rewriting.request(head).serialized)
        await send(rest)
        // The body, or whatever the protocol after an upgrade says. A client
        // that closes the connection does not want the response any more; the
        // end of this direction alone is not passed on, because many servers
        // would take it for that.
        while let bytes = await fromClient.next() { await send(bytes) }
        await stream.close()
        await response.value
    }

    private func respond(
        from stream: SandboxStream, to request: HTTPMessageHead, _ rewriting: SandboxPreviewRewriting
    ) async {
        var buffer = ByteBuffer()
        var hasStarted = false
        do {
            while !hasStarted {
                guard let head = try HTTPMessageHead.read(from: &buffer) else {
                    guard let more = try await stream.read() else { throw HTTPMessageHead.ParseError.malformed }
                    buffer.writeBytes(more)
                    continue
                }
                guard let status = head.status else { throw HTTPMessageHead.ParseError.malformed }
                // Interim responses come before the real one.
                if (102..<200).contains(status) { continue }
                try await client.write(status == 100 ? head.serialized : rewriting.response(head).serialized)
                hasStarted = status != 100
            }
            if buffer.readableBytes > 0 { try await client.write(buffer) }
            while let bytes = try await stream.read() { try await client.write(ByteBuffer(bytes: bytes)) }
            finish()
        } catch {
            if hasStarted {
                // Cut off, so that the client does not take this for the end.
                channel.close(promise: nil)
            } else {
                await reply(SandboxPreviewPage.notHTTP.response(to: request))
            }
        }
    }

    // MARK: - The client's connection

    private func reply(_ response: HTTPMessageHead.WithBody) async {
        var bytes = response.head.serialized
        bytes.writeString(response.body)
        try? await client.write(bytes)
        finish()
    }

    /// Ends the response. The client closes the connection once it has all of
    /// it; closing first could destroy what is still on its way.
    private func finish() {
        client.finish()
        _ = closeChannel(in: SandboxPreviewListener.closeTimeout)
    }

    private func closeChannel(in delay: TimeAmount) -> Scheduled<Void> {
        channel.eventLoop.scheduleTask(in: delay) { channel.close(promise: nil) }
    }
}
