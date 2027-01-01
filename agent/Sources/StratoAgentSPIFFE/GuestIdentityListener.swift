import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// Accepts the connections guests open for their identity, and hands each one
/// to the Workload API of the guest it came from.
///
/// Two transports lead here. Firecracker turns a sandbox's vsock dial into a
/// connection to a Unix socket in that sandbox's own jail, so the socket itself
/// says who is calling. QEMU guests reach one AF_VSOCK port shared by the host,
/// where the kernel reports the caller's context ID.
public final class GuestIdentityListener: Sendable {
    /// The user and group a Unix socket is given to: the jail's Firecracker,
    /// which is the process that connects.
    public struct Owner: Sendable {
        let uid: UInt32
        let gid: UInt32

        public init(uid: UInt32, gid: UInt32) {
            self.uid = uid
            self.gid = gid
        }
    }

    private let connections: GuestIdentityConnections
    private let listener: any Channel

    private init(connections: GuestIdentityConnections, listener: any Channel) {
        self.connections = connections
        self.listener = listener
    }

    /// Serve one guest on the Unix socket at `path`, replacing a stale socket.
    public static func unix(
        path: String, owner: Owner? = nil, api: GuestWorkloadAPI, logger: Logger
    ) async throws -> GuestIdentityListener {
        let descriptor = try GuestIdentitySocket.bind(path: path, owner: owner)
        return try await start(logger: logger, peer: { _ in nil }, resolve: { _ in api }) { bootstrap in
            // Takes ownership of the descriptor, on failure too.
            try await bootstrap.withBoundSocket(descriptor).get()
        }
    }

    /// Serve every QEMU guest of this host. `resolve` maps the caller's context
    /// ID to its guest, and answers nil for one that is not a guest here.
    public static func vsock(
        port: UInt32 = GuestIdentityChannelProtocol.port, logger: Logger,
        resolve: @escaping @Sendable (_ contextID: UInt32) async -> GuestWorkloadAPI?
    ) async throws -> GuestIdentityListener {
        try await start(
            logger: logger,
            peer: { channel in
                guard let options = channel.syncOptions else { throw ChannelError.operationUnsupported }
                return try options.getOption(.remoteVsockAddress).cid.rawValue
            },
            resolve: { contextID in
                guard let contextID else { return nil }
                return await resolve(contextID)
            }
        ) { bootstrap in
            try await bootstrap.bind(to: VsockAddress(cid: .any, port: .init(rawValue: port))).get()
        }
    }

    private static func start(
        logger: Logger, peer: @escaping @Sendable (any Channel) throws -> UInt32?,
        resolve: @escaping @Sendable (UInt32?) async -> GuestWorkloadAPI?,
        bind: (ServerBootstrap) async throws -> any Channel
    ) async throws -> GuestIdentityListener {
        let connections = GuestIdentityConnections(logger: logger, peer: peer, resolve: resolve)
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog, value: 64)
            // Nothing past the hello is read before the guest is known and its
            // server is attached.
            .childChannelOption(.autoRead, value: false)
            .childChannelInitializer { connections.initialize($0) }
        return GuestIdentityListener(connections: connections, listener: try await bind(bootstrap))
    }

    /// Stop accepting, and close every connection accepted here. Returns once
    /// all are closed.
    public func close() async {
        try? await listener.close().get()
        await connections.close()
    }
}

/// The connections of one listener, from accept to close.
private final class GuestIdentityConnections: Sendable {
    /// Room for the connections a guest may hold and as many again that are
    /// being refused or have not said hello. Past it they are just closed, so
    /// a guest cannot use up the host's file descriptors.
    private static let maximumPerPeer = 2 * GuestIdentityChannelProtocol.maximumConnectionsPerGuest

    private struct State {
        var isClosed = false
        var open: [ObjectIdentifier: any Channel] = [:]
        var perPeer: [UInt32?: Int] = [:]
    }

    private let state = NIOLockedValueBox(State())
    private let logger: Logger
    /// The caller's context ID, or nil on a transport that has one caller.
    private let peer: @Sendable (any Channel) throws -> UInt32?
    private let resolve: @Sendable (UInt32?) async -> GuestWorkloadAPI?

    init(
        logger: Logger, peer: @escaping @Sendable (any Channel) throws -> UInt32?,
        resolve: @escaping @Sendable (UInt32?) async -> GuestWorkloadAPI?
    ) {
        self.logger = logger
        self.peer = peer
        self.resolve = resolve
    }

    func initialize(_ channel: any Channel) -> EventLoopFuture<Void> {
        let hello = channel.eventLoop.makePromise(of: GuestIdentityChannelProtocol.Hello.self)
        return channel.eventLoop.makeCompletedFuture {
            let peer = try self.peer(channel)
            guard track(channel, peer: peer) else { throw ChannelError.ioOnClosedChannel }
            try channel.pipeline.syncOperations.addHandler(
                GuestIdentityHelloHandler(hello: hello), name: GuestIdentityHelloHandler.name)
            Task { await self.serve(channel, peer: peer, hello: hello.futureResult) }
        }.flatMapErrorThrowing { error in
            hello.fail(error)
            throw error
        }
    }

    private func track(_ channel: any Channel, peer: UInt32?) -> Bool {
        let key = ObjectIdentifier(channel)
        let isTracked = state.withLockedValue { state in
            guard !state.isClosed, state.perPeer[peer, default: 0] < Self.maximumPerPeer else { return false }
            state.open[key] = channel
            state.perPeer[peer, default: 0] += 1
            return true
        }
        guard isTracked else { return false }
        channel.closeFuture.whenComplete { _ in
            self.state.withLockedValue { state in
                state.open[key] = nil
                state.perPeer[peer, default: 1] -= 1
                if state.perPeer[peer] == 0 { state.perPeer[peer] = nil }
            }
        }
        return true
    }

    private func serve(
        _ channel: any Channel, peer: UInt32?, hello: EventLoopFuture<GuestIdentityChannelProtocol.Hello>
    ) async {
        do {
            let hello = try await hello.get()
            guard let api = await resolve(peer) else {
                try await refuse(channel, .notPlaced)
                return
            }
            if let refusal = await api.admit(hello, on: channel) {
                try await refuse(channel, refusal)
                return
            }
            try await reply(.ready, on: channel)
            if hello.role == GuestIdentityChannelProtocol.Role.stream.rawValue {
                try await api.serve(channel)
            } else {
                try await channel.pipeline.addHandler(GuestIdentityPresenceHandler())
            }
            // Passes on whatever arrived behind the hello.
            try await channel.pipeline.removeHandler(name: GuestIdentityHelloHandler.name)
            try await channel.setOption(.autoRead, value: true).get()
        } catch {
            logger.debug(
                "Closing a guest identity connection",
                metadata: ["error": .string("\(error)"), "peer": .string(peer.map(String.init) ?? "unix")])
            channel.close(promise: nil)
        }
    }

    private func refuse(_ channel: any Channel, _ refusal: GuestIdentityChannelProtocol.Refusal) async throws {
        logger.debug("Refused a guest identity connection", metadata: ["reason": .string(refusal.rawValue)])
        try await reply(.refused(refusal), on: channel)
        try await channel.close().get()
    }

    private func reply(_ reply: GuestIdentityChannelProtocol.Reply, on channel: any Channel) async throws {
        try await channel.writeAndFlush(ByteBuffer(bytes: reply.encodedLine())).get()
    }

    func close() async {
        let open = state.withLockedValue { state in
            state.isClosed = true
            return Array(state.open.values)
        }
        for channel in open { try? await channel.close().get() }
    }
}

/// Reads the hello line, and holds anything after it until it is removed.
private final class GuestIdentityHelloHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    static let name = "strato.guest-identity.hello"

    enum Invalid: Error {
        case timedOut
        case tooLong
        case notAHello
    }

    private let hello: EventLoopPromise<GuestIdentityChannelProtocol.Hello>
    private var received = ByteBuffer()
    private var isComplete = false
    private var timeout: Scheduled<Void>?

    init(hello: EventLoopPromise<GuestIdentityChannelProtocol.Hello>) { self.hello = hello }

    func handlerAdded(context: ChannelHandlerContext) {
        timeout = context.eventLoop.scheduleTask(in: .init(GuestIdentityChannelProtocol.helloTimeout)) { [hello] in
            hello.fail(Invalid.timedOut)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        received.writeImmutableBuffer(unwrapInboundIn(data))
        guard !isComplete else { return }

        let line: ByteBuffer?
        if let end = received.readableBytesView.firstIndex(of: 0x0A) {
            line = received.readSlice(length: end - received.readerIndex)
            received.moveReaderIndex(forwardBy: 1)
        } else {
            line = nil
        }
        guard (line?.readableBytes ?? received.readableBytes) < GuestIdentityChannelProtocol.maximumLineBytes else {
            return finish(.failure(Invalid.tooLong))
        }
        guard let line else { return }
        guard
            let decoded = try? JSONDecoder().decode(
                GuestIdentityChannelProtocol.Hello.self, from: Data(line.readableBytesView)),
            decoded.type == "open"
        else { return finish(.failure(Invalid.notAHello)) }
        finish(.success(decoded))
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if isComplete { context.fireChannelReadComplete() } else { context.read() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(ChannelError.eof))
        context.fireChannelInactive()
    }

    func removeHandler(context: ChannelHandlerContext, removalToken: ChannelHandlerContext.RemovalToken) {
        if received.readableBytes > 0 {
            context.fireChannelRead(wrapInboundOut(received))
            context.fireChannelReadComplete()
        }
        context.leavePipeline(removalToken: removalToken)
    }

    private func finish(_ result: Result<GuestIdentityChannelProtocol.Hello, any Error>) {
        guard !isComplete else { return }
        isComplete = true
        timeout?.cancel()
        hello.completeWith(result)
    }
}

/// A presence connection says nothing. One that does is not one.
private final class GuestIdentityPresenceHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.close(promise: nil)
    }
}

/// Binds a Unix socket where a jailed, untrusted process owns the directory.
enum GuestIdentitySocket {
    /// Returns a bound descriptor, which the caller owns.
    ///
    /// The directory is opened once, without following a symlink, and the
    /// socket is replaced, bound and given away relative to it. Someone who can
    /// rename things in the jail therefore cannot point any of those at the
    /// rest of the host. Going through the descriptor also keeps the address
    /// within `sun_path`, which a jail's host path can exceed.
    static func bind(path: String, owner: GuestIdentityListener.Owner?) throws -> CInt {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let directory = open(
            url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw IOError(errnoCode: errno, reason: "open socket directory") }
        defer { close(directory) }

        guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
            throw IOError(errnoCode: errno, reason: "replace socket")
        }

        #if os(Linux)
        let descriptor = socket(AF_UNIX, CInt(SOCK_STREAM.rawValue) | CInt(SOCK_CLOEXEC.rawValue), 0)
        let address = try SocketAddress(unixDomainSocketPath: "/proc/self/fd/\(directory)/\(name)")
        #else
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        let address = try SocketAddress(unixDomainSocketPath: path)
        #endif
        guard descriptor >= 0 else { throw IOError(errnoCode: errno, reason: "socket") }
        #if os(Linux)
        // Linux creates the socket file with the descriptor's mode.
        _ = fchmod(descriptor, 0o600)
        #endif
        let bound = address.withSockAddr { pointer, length in
            #if os(Linux)
            Glibc.bind(descriptor, pointer, socklen_t(length))
            #else
            Darwin.bind(descriptor, pointer, socklen_t(length))
            #endif
        }
        guard bound == 0 else {
            let error = IOError(errnoCode: errno, reason: "bind socket")
            close(descriptor)
            throw error
        }
        #if os(macOS)
        // Darwin assigns the mode at bind time. Set it on the directory entry
        // before handing the socket to the listener.
        guard fchmodat(directory, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
            let error = IOError(errnoCode: errno, reason: "set socket mode")
            close(descriptor)
            unlinkat(directory, name, 0)
            throw error
        }
        #endif
        if let owner, fchownat(directory, name, owner.uid, owner.gid, AT_SYMLINK_NOFOLLOW) != 0 {
            let error = IOError(errnoCode: errno, reason: "give away socket")
            close(descriptor)
            unlinkat(directory, name, 0)
            throw error
        }
        return descriptor
    }
}
