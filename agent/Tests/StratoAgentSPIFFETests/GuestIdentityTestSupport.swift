import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import StratoShared

@testable import StratoAgentSPIFFE

/// Publishes whatever a test sets, the way the issuer does.
final class FakeGuestCredentialSource: GuestCredentialSource {
    private struct State {
        var current: [GuestWorkload: GuestCredentialState] = [:]
        var subscribers: [GuestWorkload: [AsyncStream<GuestCredentialState>.Continuation]] = [:]
    }
    private let state = NIOLockedValueBox(State())

    func states(for guest: GuestWorkload) -> AsyncStream<GuestCredentialState> {
        let (stream, continuation) = AsyncStream<GuestCredentialState>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        state.withLockedValue { state in
            continuation.yield(state.current[guest] ?? .withheld(.disabled))
            state.subscribers[guest, default: []].append(continuation)
        }
        return stream
    }

    func publish(_ new: GuestCredentialState, for guest: GuestWorkload) {
        state.withLockedValue { state in
            state.current[guest] = new
            for subscriber in state.subscribers[guest] ?? [] { subscriber.yield(new) }
        }
    }

    func finish(_ guest: GuestWorkload) {
        state.withLockedValue { state in
            for subscriber in state.subscribers.removeValue(forKey: guest) ?? [] { subscriber.finish() }
        }
    }
}

/// One guest served over a Unix socket, as a Firecracker sandbox is.
struct GuestIdentityHarness: Sendable {
    /// The listener opens the parent directory without following symlinks.
    /// Keep paths short enough for a Unix socket even on macOS.
    static func socketPath() -> String {
        #if os(macOS)
        let directory = "/private/tmp"
        #else
        let directory = "/tmp"
        #endif
        return "\(directory)/strato-gi-\(UUID().uuidString).sock"
    }

    let guest: GuestWorkload
    let source: FakeGuestCredentialSource
    let api: GuestWorkloadAPI
    let listener: GuestIdentityListener
    let path: String
    let meter: GuestIdentityMeter

    /// The numbers for this guest's kind.
    var health: GuestIdentityKindHealth? {
        let health = meter.health(
            of: [.init(workload: guest, credential: nil, isRefused: false, failingSince: nil)], at: Date())
        return guest.kind == .vm ? health?.vms : health?.sandboxes
    }

    static func run<Result: Sendable>(
        guest: GuestWorkload = GuestWorkload(kind: .sandbox, id: UUID()),
        state: GuestCredentialState,
        beforeDelivery: @escaping @Sendable (GuestCredential) throws -> Void = { _ in },
        _ body: @Sendable (GuestIdentityHarness) async throws -> Result
    ) async throws -> Result {
        let logger = Logger(label: "test.guest-identity")
        let source = FakeGuestCredentialSource()
        source.publish(state, for: guest)
        let meter = GuestIdentityMeter()
        let api = GuestWorkloadAPI(
            guest: guest, source: source, meter: meter, logger: logger, beforeDelivery: beforeDelivery)
        await api.start()
        let path = socketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let listener = try await GuestIdentityListener.unix(path: path, api: api, logger: logger)
        let harness = GuestIdentityHarness(
            guest: guest, source: source, api: api, listener: listener, path: path, meter: meter)
        do {
            let result = try await body(harness)
            await listener.close()
            await api.shutdown()
            return result
        } catch {
            await listener.close()
            await api.shutdown()
            throw error
        }
    }

    func waitForState(_ matches: (GuestCredentialState) -> Bool) async throws {
        let (id, states) = await api.states()
        for await state in states where matches(state) { break }
        await api.unsubscribe(id)
    }

    func connect() async throws -> GuestSideConnection { try await GuestSideConnection.open(path: path) }

    /// A Workload API client in the guest, behind its forwarder.
    func withClient<Result: Sendable>(
        _ body: @Sendable (GuestWorkloadAPIClient) async throws -> Result
    ) async throws -> Result {
        try await GuestWorkloadAPIClient.run(path: path, body)
    }
}

/// The two RPCs, as any SPIFFE client calls them.
struct GuestWorkloadAPIClient: Sendable {
    let client: GRPCClient<HTTP2ClientTransport.WrappedChannel>

    static let securityHeader: Metadata = ["workload.spiffe.io": "true"]

    /// Connect to the host's end of an identity channel and run `body`.
    static func run<Result: Sendable>(
        path: String, _ body: @Sendable (GuestWorkloadAPIClient) async throws -> Result
    ) async throws -> Result {
        let transport = try await HTTP2ClientTransport.WrappedChannel.wrapping { configure in
            let connection = try await GuestSideConnection.open(path: path)
            let reply = try await connection.hello(.init(role: .stream, forwarderVersion: "test"))
            guard reply == .ready else { throw GuestSideConnection.Unexpected.reply(reply) }
            let configured = try await connection.channel.eventLoop.flatSubmit {
                configure(connection.channel)
            }.get()
            try await connection.release()
            return configured
        }
        return try await withGRPCClient(transport: transport) { try await body(GuestWorkloadAPIClient(client: $0)) }
    }

    static func firstSVID(path: String) async throws -> Workload_X509SVID? {
        try await run(path: path) { try await $0.firstSVID() }
    }

    func fetchX509SVID<Result: Sendable>(
        metadata: Metadata = securityHeader,
        _ body: @Sendable @escaping (RPCAsyncSequence<Workload_X509SVIDResponse, any Error>) async throws -> Result
    ) async throws -> Result {
        try await client.serverStreaming(
            request: ClientRequest(message: Workload_X509SVIDRequest(), metadata: metadata),
            descriptor: GuestWorkloadAPIService.fetchX509SVID,
            serializer: ProtobufSerializer<Workload_X509SVIDRequest>(),
            deserializer: ProtobufDeserializer<Workload_X509SVIDResponse>(),
            options: .defaults
        ) { try await body($0.messages) }
    }

    func firstBundles() async throws -> Workload_X509BundlesResponse? {
        try await client.serverStreaming(
            request: ClientRequest(message: Workload_X509BundlesRequest(), metadata: Self.securityHeader),
            descriptor: GuestWorkloadAPIService.fetchX509Bundles,
            serializer: ProtobufSerializer<Workload_X509BundlesRequest>(),
            deserializer: ProtobufDeserializer<Workload_X509BundlesResponse>(),
            options: .defaults
        ) { response in
            for try await message in response.messages { return message }
            return nil
        }
    }

    func firstSVID() async throws -> Workload_X509SVID? {
        try await fetchX509SVID { messages in
            for try await message in messages { return message.svids.first }
            return nil
        }
    }

    /// The status a call ends with, or nil if it delivered an SVID.
    func refusal(metadata: Metadata = securityHeader) async throws -> RPCError.Code? {
        do {
            return try await fetchX509SVID(metadata: metadata) { messages in
                for try await _ in messages { return nil }
                return .unknown
            }
        } catch let error as RPCError {
            return error.code
        }
    }
}

/// The guest's end of one identity connection.
struct GuestSideConnection: Sendable {
    enum Unexpected: Error {
        case reply(GuestIdentityChannelProtocol.Reply)
        case closed
    }

    let channel: any Channel
    private let line: EventLoopFuture<Data>

    static func open(path: String) async throws -> GuestSideConnection {
        let line = MultiThreadedEventLoopGroup.singleton.any().makePromise(of: Data.self)
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(FirstLine(line: line), name: "line")
                    }
                }
                .connect(unixDomainSocketPath: path).get()
            return GuestSideConnection(channel: channel, line: line.futureResult)
        } catch {
            line.fail(error)
            throw error
        }
    }

    func hello(_ hello: GuestIdentityChannelProtocol.Hello) async throws -> GuestIdentityChannelProtocol.Reply {
        try await send(JSONEncoder().encode(hello) + Data([0x0A]))
        return try await reply()
    }

    func send(_ data: Data) async throws { try await channel.writeAndFlush(ByteBuffer(bytes: data)).get() }

    /// Throws ``Unexpected/closed`` if the host hangs up without a word.
    func reply() async throws -> GuestIdentityChannelProtocol.Reply { try await .decode(line: line.get()) }

    func release() async throws { try await channel.pipeline.removeHandler(name: "line").get() }

    func waitUntilClosed() async throws { try await channel.closeFuture.get() }

    func close() async { try? await channel.close().get() }

    private final class FirstLine: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer
        private let line: EventLoopPromise<Data>
        private var received = ByteBuffer()
        private var isDone = false

        init(line: EventLoopPromise<Data>) { self.line = line }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            received.writeImmutableBuffer(unwrapInboundIn(data))
            guard !isDone, let end = received.readableBytesView.firstIndex(of: 0x0A) else { return }
            isDone = true
            line.succeed(Data(received.readBytes(length: end - received.readerIndex)!))
            received.moveReaderIndex(forwardBy: 1)
        }

        func channelInactive(context: ChannelHandlerContext) {
            line.fail(Unexpected.closed)
            context.fireChannelInactive()
        }

        func removeHandler(context: ChannelHandlerContext, removalToken: ChannelHandlerContext.RemovalToken) {
            if received.readableBytes > 0 {
                context.fireChannelRead(wrapInboundOut(received))
                context.fireChannelReadComplete()
            }
            context.leavePipeline(removalToken: removalToken)
        }
    }
}
