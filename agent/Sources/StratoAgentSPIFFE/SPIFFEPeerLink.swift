import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import SPIFFEVerification
import X509

// Direct agent-to-agent connections (STR-13). Every other connection an agent
// makes goes to the control plane; a live migration is the one thing two agents
// say to each other, because a guest's memory should not travel through a
// third machine.
//
// Both ends authenticate with the X.509-SVID they already hold, and both pin
// the exact SPIFFE ID the control plane named. Being in the trust domain is not
// enough on either side.

public enum SPIFFEPeerLinkError: Error, LocalizedError, Sendable, Equatable {
    case closed
    case messageTooLarge(Int)
    case peerIdentityUnavailable
    case timedOut(String)
    case invalidEndpoint(String)

    public var errorDescription: String? {
        switch self {
        case .closed: return "the other agent closed the connection"
        case .messageTooLarge(let bytes): return "a \(bytes)-byte message exceeds the peer link's limit"
        case .peerIdentityUnavailable: return "the other agent's verified SPIFFE ID could not be read"
        case .timedOut(let what): return "timed out waiting for \(what)"
        case .invalidEndpoint(let endpoint): return "'\(endpoint)' is not a host:port endpoint"
        }
    }
}

/// `host:port`, with an IPv6 host in brackets.
public struct PeerEndpoint: Sendable, Equatable, CustomStringConvertible {
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    public init(parsing text: String) throws {
        let host: Substring
        let port: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { throw SPIFFEPeerLinkError.invalidEndpoint(text) }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { throw SPIFFEPeerLinkError.invalidEndpoint(text) }
            port = rest.dropFirst()
        } else {
            guard let colon = text.lastIndex(of: ":"), text.firstIndex(of: ":") == colon else {
                throw SPIFFEPeerLinkError.invalidEndpoint(text)
            }
            host = text[..<colon]
            port = text[text.index(after: colon)...]
        }
        guard !host.isEmpty, let number = Int(port), (1...65535).contains(number) else {
            throw SPIFFEPeerLinkError.invalidEndpoint(text)
        }
        self.init(host: String(host), port: number)
    }

    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// One authenticated connection to another agent: length-prefixed messages,
/// and, once both sides agree, a raw byte stream.
///
/// Used by one task at a time, which is what makes the unchecked conformance
/// true: it may be handed from task to task but never shared. `relay` is the
/// only place that splits it, and it joins both halves before returning.
public final class SPIFFEPeerStream: @unchecked Sendable {
    /// A bootstrap seed ISO is the largest thing sent as a message.
    public static let maximumMessageBytes = 32 * 1024 * 1024

    let channel: any Channel
    private var inbound: ByteChunkReader
    private let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    private var buffered = ByteBuffer()
    private let pinnedPeer: String?

    init(
        channel: any Channel, inbound: NIOAsyncChannelInboundStream<ByteBuffer>,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>, pinnedPeer: String?
    ) {
        self.channel = channel
        self.inbound = ByteChunkReader(inbound.makeAsyncIterator())
        self.outbound = outbound
        self.pinnedPeer = pinnedPeer
    }

    /// A cancellation handle for this connection only. Capture the thread-safe
    /// channel without sharing the stream's mutable buffers.
    package var closeConnection: @Sendable () -> Void {
        { [channel] in channel.close(promise: nil) }
    }

    /// The identity the peer proved in the TLS handshake. On a listener this is
    /// only known once the handshake is over, so read a message first.
    public func peerSPIFFEID() async throws -> String {
        if let pinnedPeer { return pinnedPeer }
        guard let certificate = try await channel.nioSSL_peerCertificate().get(),
            let identity = SPIFFEPeerVerifier.spiffeID(of: certificate)
        else { throw SPIFFEPeerLinkError.peerIdentityUnavailable }
        return identity
    }

    public func send(_ message: Data) async throws {
        guard message.count <= Self.maximumMessageBytes else {
            throw SPIFFEPeerLinkError.messageTooLarge(message.count)
        }
        var frame = channel.allocator.buffer(capacity: message.count + 4)
        frame.writeInteger(UInt32(message.count))
        frame.writeBytes(message)
        try await outbound.write(frame)
    }

    /// Bytes without a length in front, for tests of what the other end refuses.
    func sendRaw(_ bytes: ByteBuffer) async throws { try await outbound.write(bytes) }

    /// The next message. Throws `closed` when the peer hangs up instead.
    public func receive() async throws -> Data {
        while true {
            if let length = buffered.getInteger(at: buffered.readerIndex, as: UInt32.self) {
                guard length <= Self.maximumMessageBytes else {
                    throw SPIFFEPeerLinkError.messageTooLarge(Int(length))
                }
                if buffered.readableBytes >= 4 + Int(length) {
                    buffered.moveReaderIndex(forwardBy: 4)
                    let message = buffered.readData(length: Int(length)) ?? Data()
                    buffered.discardReadBytes()
                    return message
                }
            }
            do {
                guard var chunk = try await inbound.next() else { throw SPIFFEPeerLinkError.closed }
                buffered.writeBuffer(&chunk)
            } catch NIOSSLError.uncleanShutdown {
                // What an agent that was killed leaves behind.
                throw SPIFFEPeerLinkError.closed
            }
        }
    }

    /// Wait for a sender-first protocol without consuming its first bytes.
    /// The relay forwards the buffered prefix before reading another chunk.
    package func waitForRelayData() async throws {
        while buffered.readableBytes == 0 {
            guard var chunk = try await inbound.next() else { throw SPIFFEPeerLinkError.closed }
            buffered.writeBuffer(&chunk)
        }
    }

    /// Copies bytes both ways between this connection and a local socket until
    /// either side ends, then closes both.
    ///
    /// Closing both ends on *any* outcome matters: a QEMU whose migration
    /// socket stays open after the far side has gone waits on it forever
    /// instead of failing the migration and resuming the guest.
    public func relay(with local: LocalByteStream, counting: (@Sendable (Int) -> Void)? = nil) async {
        let leftover = buffered
        buffered.clear()
        let peer = channel
        let peerInbound = inbound
        let peerOutbound = outbound
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    if leftover.readableBytes > 0 { try await local.outbound.write(leftover) }
                    while let chunk = try await peerInbound.next() { try await local.outbound.write(chunk) }
                    try await local.channel.writeAndFlush(ByteBuffer()).get()
                } catch {}
                try? await local.channel.close().get()
            }
            group.addTask {
                do {
                    while let chunk = try await local.inbound.next() {
                        counting?(chunk.readableBytes)
                        try await peerOutbound.write(chunk)
                    }
                    // Everything the local side wrote has to be on the wire
                    // before the close below abandons it.
                    try await peer.writeAndFlush(ByteBuffer()).get()
                } catch {}
                try? await peer.close().get()
            }
            await group.waitForAll()
        }
    }
}

/// The local end of a relay: a hypervisor's Unix-domain migration socket.
public struct LocalByteStream: Sendable {
    let channel: any Channel
    let inbound: ByteChunkReader
    let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
}

/// An inbound iterator that can be handed to the one task that reads it.
///
/// `NIOAsyncChannelInboundStream` allows one iterator and does not make it
/// `Sendable`. Every use here has exactly one reader at a time: a stream is
/// owned by one task, and `relay` gives each direction to one child and waits
/// for it.
final class ByteChunkReader: @unchecked Sendable {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator

    init(_ iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator) { self.iterator = iterator }

    func next() async throws -> ByteBuffer? { try await iterator.next() }
}

/// A connection a listener has accepted and somebody still has to collect.
///
/// NIO traps when an async channel is released without having been used, and a
/// connection accepted just as its listener closes is released exactly so. This
/// closes it instead.
public final class AcceptedConnection: Sendable {
    public typealias Connection = NIOAsyncChannel<ByteBuffer, ByteBuffer>
    private let unclaimed: Mutex<Connection?>

    /// Call on the channel's event loop.
    public init(wrapping channel: any Channel) throws {
        unclaimed = Mutex(try Connection(wrappingChannelSynchronously: channel))
    }

    /// The connection, once. The caller has to run `executeThenClose` on it.
    public func claim() throws -> Connection {
        try unclaimed.withLock { connection in
            guard let claimed = connection else { throw SPIFFEPeerLinkError.closed }
            connection = nil
            return claimed
        }
    }

    deinit {
        guard let connection = unclaimed.withLock({ $0 }) else { return }
        Task { try? await connection.executeThenClose { _, _ in } }
    }
}

public enum SPIFFEPeerLink {
    public static let handshakeTimeout: Duration = .seconds(15)

    /// How long a peer may acknowledge nothing before the connection is dead.
    ///
    /// By default TCP takes about 15 minutes to notice a host that lost power.
    /// A QEMU that cannot send its guest stops serving that guest's I/O, and
    /// does not react to a cancel either, until its socket closes.
    static let silenceLimitSeconds = 15

    /// Call on the channel's event loop.
    static func setSocketOptions(on channel: any Channel) throws {
        guard let options = channel.syncOptions else { return }
        func set(_ option: CInt, _ value: Int) throws {
            try options.setOption(
                ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), SocketOptionName(option)),
                value: SocketOptionValue(value))
        }
        try set(TCP_NODELAY, 1)
        try options.setOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
        #if os(Linux)
        try set(TCP_USER_TIMEOUT, silenceLimitSeconds * 1000)
        // The same limit for a side that only waits for data.
        try set(TCP_KEEPIDLE, silenceLimitSeconds / 3)
        try set(TCP_KEEPINTVL, silenceLimitSeconds / 3)
        try set(TCP_KEEPCNT, 2)
        #endif
    }

    /// Dials `endpoint`, requires the peer to be exactly `expectedPeer`, and
    /// runs `body` with the connection. The connection closes when `body`
    /// returns or throws.
    public static func dial<T: Sendable>(
        _ endpoint: PeerEndpoint, expectedPeer: String, svid: X509SVID, on group: any EventLoopGroup,
        logger: Logger, _ body: (SPIFFEPeerStream) async throws -> T
    ) async throws -> T {
        let pinning = try SPIFFEPeerPinning(expectedSPIFFEID: expectedPeer, svid: svid)
        var configuration = try SPIFFETLSConfig.makeClientConfiguration(
            svid: svid, peerTrustDomain: SPIFFEIdentity(uri: expectedPeer)?.trustDomain)
        configuration.minimumTLSVersion = .tlsv13
        let context = try NIOSSLContext(configuration: configuration)
        let connection = try await ClientBootstrap(group: group)
            .connectTimeout(.seconds(10))
            .connect(host: endpoint.host, port: endpoint.port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try setSocketOptions(on: channel)
                    let handler = try NIOSSLClientHandler(
                        context: context, serverHostname: nil,
                        customVerificationCallbackWithMetadata: { certificates, promise in
                            SPIFFEPeerVerifier.verifyPeerChain(
                                certificates, roots: pinning.trustRoots, expectedSPIFFEID: expectedPeer,
                                peerDescription: "peer agent", logger: logger, promise: promise)
                        })
                    try channel.pipeline.syncOperations.addHandler(handler)
                    return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        return try await run(connection, pinnedPeer: expectedPeer, body)
    }

    /// Accepts one connection on a Unix socket this process creates at `path`,
    /// then relays between it and `peer`.
    public static func relayAccepted(
        at path: String, permissions: mode_t = 0o600, peer: SPIFFEPeerStream, on group: any EventLoopGroup,
        listening: @Sendable () -> Void, counting: (@Sendable (Int) -> Void)? = nil
    ) async throws {
        unlink(path)
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 1)
            .bind(unixDomainSocketPath: path) { channel in
                channel.eventLoop.makeCompletedFuture { try AcceptedConnection(wrapping: channel) }
            }
        defer { unlink(path) }
        try await server.executeThenClose { accepted in
            guard chmod(path, permissions) == 0 else { throw IOError(errnoCode: errno, reason: "chmod") }
            listening()
            for try await connection in accepted {
                try await withLocal(connection.claim()) { await peer.relay(with: $0, counting: counting) }
                return
            }
        }
        try Task.checkCancellation()
    }

    /// Connects to the Unix socket at `path` and relays between it and `peer`.
    public static func relayConnected(
        to path: String, peer: SPIFFEPeerStream, on group: any EventLoopGroup
    ) async throws {
        let connection = try await ClientBootstrap(group: group)
            .connect(unixDomainSocketPath: path) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        try await withLocal(connection) { await peer.relay(with: $0) }
    }

    private static func withLocal(
        _ connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>, _ body: (LocalByteStream) async -> Void
    ) async throws {
        try await closingOnCancel(connection.channel) {
            try await connection.executeThenClose { inbound, outbound in
                await body(
                    LocalByteStream(
                        channel: connection.channel, inbound: ByteChunkReader(inbound.makeAsyncIterator()),
                        outbound: outbound))
            }
        }
    }

    static func run<T: Sendable>(
        _ connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>, pinnedPeer: String?,
        _ body: (SPIFFEPeerStream) async throws -> T
    ) async throws -> T {
        try await closingOnCancel(connection.channel) {
            try await connection.executeThenClose { inbound, outbound in
                try await body(
                    SPIFFEPeerStream(
                        channel: connection.channel, inbound: inbound, outbound: outbound, pinnedPeer: pinnedPeer))
            }
        }
    }

    /// Cancelling the task that owns a connection hangs up. That is how a
    /// cancelled migration reaches the other agent and both hypervisors.
    private static func closingOnCancel<T: Sendable>(
        _ channel: any Channel, _ body: () async throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler(operation: body) { channel.close(promise: nil) }
    }
}

/// Accepts connections from the peers it is currently told to expect.
public final class SPIFFEPeerListener: Sendable {
    /// Nothing legitimate needs more: a migration uses two connections, and an
    /// unauthenticated client can only hold one until the handshake deadline.
    static let maximumConnections = 32

    private let endpoint: PeerEndpoint
    private let group: any EventLoopGroup
    private let identity: @Sendable () async throws -> X509SVID
    private let expectedPeers: @Sendable () async -> Set<String>
    private let logger: Logger
    private let handshakeTimeout: Duration

    /// - Parameters:
    ///   - identity: Asked for every connection, so a rotated SVID needs no
    ///     rebinding.
    ///   - expectedPeers: Asked for every connection. A peer outside the set
    ///     fails the TLS handshake.
    public init(
        endpoint: PeerEndpoint, on group: any EventLoopGroup, logger: Logger,
        handshakeTimeout: Duration = SPIFFEPeerLink.handshakeTimeout,
        identity: @escaping @Sendable () async throws -> X509SVID,
        expectedPeers: @escaping @Sendable () async -> Set<String>
    ) {
        self.endpoint = endpoint
        self.group = group
        self.logger = logger
        self.handshakeTimeout = handshakeTimeout
        self.identity = identity
        self.expectedPeers = expectedPeers
    }

    /// Listens until the calling task is cancelled. `onBound` receives the port,
    /// which differs from the requested one only when that was 0.
    public func run(
        onBound: @Sendable (Int) async -> Void = { _ in },
        handler: @escaping @Sendable (SPIFFEPeerStream) async -> Void
    ) async throws {
        let logger = logger
        let identity = identity
        let expectedPeers = expectedPeers
        let deadline = TimeAmount(handshakeTimeout)
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: endpoint.host, port: endpoint.port) { channel in
                channel.eventLoop.makeFutureWithTask {
                    try await Self.serverMaterial(svid: identity(), peers: expectedPeers())
                }.flatMapThrowing { material in
                    try SPIFFEPeerLink.setSocketOptions(on: channel)
                    let handler = NIOSSLServerHandler(
                        context: material.context,
                        customVerificationCallbackWithMetadata: { certificates, promise in
                            SPIFFEPeerVerifier.verifyPeerChain(
                                certificates, rootsByExpectedSPIFFEID: material.roots,
                                peerDescription: "peer agent", logger: logger, promise: promise)
                        })
                    try channel.pipeline.syncOperations.addHandlers([handler, HandshakeDeadline(deadline)])
                    return try AcceptedConnection(wrapping: channel)
                }
            }
        try await withTaskCancellationHandler {
            try await server.executeThenClose { accepted in
                await onBound(server.channel.localAddress?.port ?? endpoint.port)
                await withDiscardingTaskGroup { tasks in
                    let active = ConnectionCount()
                    do {
                        for try await connection in accepted {
                            // One too many closes as it goes out of scope.
                            guard active.enter(limit: Self.maximumConnections) else { continue }
                            tasks.addTask {
                                defer { active.leave() }
                                do {
                                    try await SPIFFEPeerLink.run(connection.claim(), pinnedPeer: nil) {
                                        await handler($0)
                                    }
                                } catch {
                                    logger.debug(
                                        "Peer agent connection ended",
                                        metadata: ["error": .string(String(describing: error))])
                                }
                            }
                        }
                    } catch {
                        logger.warning(
                            "Peer agent listener stopped", metadata: ["error": .string(String(describing: error))])
                    }
                    tasks.cancelAll()
                }
            }
        } onCancel: {
            server.channel.close(promise: nil)
        }
    }

    private struct ServerMaterial: Sendable {
        let context: NIOSSLContext
        let roots: [String: [Certificate]]
    }

    private static func serverMaterial(svid: X509SVID, peers: Set<String>) throws -> ServerMaterial {
        var roots: [String: [Certificate]] = [:]
        for peer in peers { roots[peer] = try SPIFFEPeerPinning(expectedSPIFFEID: peer, svid: svid).trustRoots }
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: try svid.certificateChain.map {
                .certificate(try NIOSSLCertificate(bytes: [UInt8]($0.utf8), format: .pem))
            },
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: [UInt8](svid.privateKey.utf8), format: .pem)))
        configuration.minimumTLSVersion = .tlsv13
        // Anything but `.none` is what makes the server ask for a client
        // certificate at all. The callback then replaces the verification.
        configuration.certificateVerification = .noHostnameVerification
        configuration.trustRoots = .certificates(
            try svid.trustBundle.map { try NIOSSLCertificate(bytes: [UInt8]($0.utf8), format: .pem) })
        return ServerMaterial(context: try NIOSSLContext(configuration: configuration), roots: roots)
    }
}

/// Hangs up on a client that connects and never proves who it is.
private final class HandshakeDeadline: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let limit: TimeAmount
    private var closing: Scheduled<Void>?

    init(_ limit: TimeAmount) { self.limit = limit }

    func handlerAdded(context: ChannelHandlerContext) {
        closing = context.eventLoop.scheduleTask(in: limit) { [channel = context.channel] in
            channel.close(promise: nil)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) { closing?.cancel() }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent { closing?.cancel() }
        context.fireUserInboundEventTriggered(event)
    }
}

private final class ConnectionCount: Sendable {
    private let count = NIOLockedValueBox(0)

    func enter(limit: Int) -> Bool {
        count.withLockedValue { value in
            guard value < limit else { return false }
            value += 1
            return true
        }
    }

    func leave() { count.withLockedValue { $0 -= 1 } }
}
