import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import StratoShared

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Where a site's S3 gateway is.
public struct ObjectGatewayAddress: Equatable, Sendable {
    /// In lower case and without a dot at the end.
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Nil for a URL without a DNS name, since guests find their way by the name.
    public init?(_ endpoint: String) {
        guard let url = URLComponents(string: endpoint), let scheme = url.scheme?.lowercased(),
            ["http", "https"].contains(scheme), var host = url.host?.lowercased()
        else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard DNSNameSyntax.isValidDomainName(host), !IPFamily.ipv4.matches(host) else { return nil }
        self.init(host: host, port: url.port ?? (scheme == "https" ? 443 : 80))
    }
}

/// Passes guests' connections on to the site's S3 gateway, from the address of their
/// network's resolver (ADR 0024).
///
/// It doesn't look into them: TLS runs between the guest and the gateway. Guests
/// choose how many there are and how slow, so their number is capped, also for each
/// network, and one on which nothing moves is closed.
public actor ObjectGatewayProxy {
    /// Where it listens on each address. `ResolverFirewallRules` leads the
    /// gateway's port there.
    public static let port = 18333

    public struct Limits: Sendable, Equatable {
        public let total: Int
        public let perNetwork: Int

        public init(total: Int, perNetwork: Int) {
            self.total = total
            self.perNetwork = perNetwork
        }

        /// What fits this process: a connection takes two descriptors, and the rest
        /// of the agent needs some too.
        public static func fitting(descriptors: Int) -> Limits {
            let total = min(max((descriptors - 512) / 2, 64), 2048)
            return Limits(total: total, perNetwork: total / 2)
        }

        public static var ofThisProcess: Limits {
            var limit = rlimit()
            #if canImport(Glibc)
            let result = getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit)
            #else
            let result = getrlimit(RLIMIT_NOFILE, &limit)
            #endif
            return fitting(descriptors: result == 0 ? Int(clamping: limit.rlim_cur) : 1024)
        }
    }

    /// What one network's guests get.
    public struct Route: Equatable, Sendable {
        public let address: String
        public let gateway: ObjectGatewayAddress

        public init(address: String, gateway: ObjectGatewayAddress) {
            self.address = address
            self.gateway = gateway
        }
    }

    private let group: any EventLoopGroup
    private let listenPort: Int
    private let limits: Limits
    private let idleTimeout: TimeAmount
    private let logger: Logger
    private var listeners: [UUID: (route: Route, channel: any Channel)] = [:]
    private var failures: [UUID: String] = [:]
    private let connections = NIOLockedValueBox<[UUID: Int]>([:])
    /// When not reaching a gateway was last logged.
    private let lastFailure = NIOLockedValueBox<NIODeadline?>(nil)

    /// `port` is only for tests.
    public init(
        group: any EventLoopGroup, port: Int = ObjectGatewayProxy.port, limits: Limits = .ofThisProcess,
        idleTimeout: TimeAmount = .minutes(10), logger: Logger
    ) {
        self.group = group
        self.listenPort = port
        self.limits = limits
        self.idleTimeout = idleTimeout
        self.logger = logger
    }

    /// Listens for `wanted` and for nothing else. Returns the networks that it
    /// listens for. A change doesn't end connections that are open.
    @discardableResult
    public func converge(_ wanted: [UUID: Route]) async -> Set<UUID> {
        for (network, listener) in listeners where wanted[network] != listener.route || !listener.channel.isActive {
            listeners[network] = nil
            try? await listener.channel.close()
        }
        failures = failures.filter { wanted[$0.key] != nil }
        for (network, route) in wanted where listeners[network] == nil {
            do {
                listeners[network] = (route, try await listen(on: route, for: network))
                failures[network] = nil
            } catch {
                guard failures[network] != "\(error)" else { continue }
                failures[network] = "\(error)"
                logger.error(
                    "Guests of a network have no private object storage: can't listen at their resolver's address",
                    metadata: [
                        "networkId": .string(network.uuidString), "address": .string(route.address),
                        "error": .string("\(error)"),
                    ])
            }
        }
        return Set(listeners.keys)
    }

    func boundPort(for network: UUID) -> Int? { listeners[network]?.channel.localAddress?.port }

    private func listen(on route: Route, for network: UUID) async throws -> any Channel {
        let (connections, limits, idleTimeout) = (connections, limits, idleTimeout)
        let failed: @Sendable (any Error) -> Void = { [lastFailure, logger] error in
            // Guests can try as often as they like.
            let isNews = lastFailure.withLockedValue { last in
                let now = NIODeadline.now()
                if let last, now - last < .minutes(1) { return false }
                last = now
                return true
            }
            guard isNews else { return }
            logger.warning(
                "Can't reach the S3 gateway for a guest",
                metadata: [
                    "networkId": .string(network.uuidString),
                    "gateway": .string("\(route.gateway.host):\(route.gateway.port)"), "error": .string("\(error)"),
                ])
        }
        return try await ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 128)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.allowRemoteHalfClosure, value: true)
            .childChannelOption(.socketOption(.tcp_nodelay), value: 1)
            // Nothing is read before there is somewhere to send it.
            .childChannelOption(.autoRead, value: false)
            .childChannelInitializer { guest in
                guard connections.withLockedValue({ $0.admit(network, within: limits) }) else {
                    return guest.close()
                }
                guest.closeFuture.whenComplete { _ in connections.withLockedValue { $0.release(network) } }
                return guest.eventLoop.makeCompletedFuture {
                    let relay = ObjectGatewayRelay { relay, guest in
                        Self.connect(relay, of: guest, to: route.gateway, idleTimeout, failed)
                    }
                    try guest.pipeline.syncOperations.addHandlers([
                        IdleStateHandler(allTimeout: idleTimeout), relay,
                    ])
                }
            }
            .bind(host: route.address, port: listenPort).get()
    }

    private static func connect(
        _ relay: ObjectGatewayRelay, of guest: any Channel, to address: ObjectGatewayAddress,
        _ idleTimeout: TimeAmount, _ failed: @escaping @Sendable (any Error) -> Void
    ) {
        let relay = NIOLoopBound(relay, eventLoop: guest.eventLoop)
        ClientBootstrap(group: guest.eventLoop)
            .connectTimeout(.seconds(10))
            .channelOption(.allowRemoteHalfClosure, value: true)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .channelOption(.autoRead, value: false)
            .channelInitializer { gateway in
                gateway.eventLoop.makeCompletedFuture {
                    try gateway.pipeline.syncOperations.addHandlers([
                        IdleStateHandler(allTimeout: idleTimeout), ObjectGatewayRelay(),
                    ])
                }
            }
            .connect(host: address.host, port: address.port)
            .whenComplete { result in
                switch result {
                case .success(let gateway):
                    guard guest.isActive, gateway.isActive,
                        let other = try? gateway.pipeline.syncOperations.handler(type: ObjectGatewayRelay.self)
                    else {
                        gateway.close(promise: nil)
                        return guest.close(promise: nil)
                    }
                    ObjectGatewayRelay.join(relay.value, other)
                    for channel in [guest, gateway] {
                        channel.setOption(.autoRead, value: true).whenFailure { _ in channel.close(promise: nil) }
                    }
                case .failure(let error):
                    failed(error)
                    guest.close(promise: nil)
                }
            }
    }
}

extension [UUID: Int] {
    fileprivate mutating func admit(_ network: UUID, within limits: ObjectGatewayProxy.Limits) -> Bool {
        guard self[network, default: 0] < limits.perNetwork, values.reduce(0, +) < limits.total else { return false }
        self[network, default: 0] += 1
        return true
    }

    fileprivate mutating func release(_ network: UUID) {
        let left = self[network, default: 1] - 1
        self[network] = left > 0 ? left : nil
    }
}

/// One side of a connection that is passed on: what it reads goes to the other side,
/// no faster than that takes it.
private final class ObjectGatewayRelay: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// Finds the other side, once this one is active.
    private let connect: ((ObjectGatewayRelay, any Channel) -> Void)?
    private var context: ChannelHandlerContext?
    private var other: ObjectGatewayRelay?
    private var isReadPending = false
    /// What a guest sent before the gateway was there. That is only read if the
    /// guest has ended its side by then, so it is no more than a socket holds.
    private var early: [ByteBuffer] = []
    /// The peer sends nothing more, but may still read.
    private var hasEnded = false

    init(connect: ((ObjectGatewayRelay, any Channel) -> Void)? = nil) { self.connect = connect }

    static func join(_ guest: ObjectGatewayRelay, _ gateway: ObjectGatewayRelay) {
        guest.other = gateway
        gateway.other = guest
        for buffer in guest.early { gateway.context?.write(gateway.wrapOutboundOut(buffer), promise: nil) }
        guest.early = []
        if guest.hasEnded { gateway.finish(.output) } else { gateway.context?.flush() }
    }

    private var isWritable: Bool { context?.channel.isWritable ?? false }

    /// Closes this side once all that was written to it is out.
    private func finish(_ mode: CloseMode) {
        guard let context else { return }
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(ByteBuffer())).whenComplete { _ in
            channel.close(mode: mode, promise: nil)
        }
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelActive(context: ChannelHandlerContext) {
        connect?(self, context.channel)
        context.fireChannelActive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        other = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if let other { other.context?.write(data, promise: nil) } else { early.append(unwrapInboundIn(data)) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        other?.context?.flush()
        context.fireChannelReadComplete()
    }

    func read(context: ChannelHandlerContext) {
        // Reading on after the end is an error.
        guard !hasEnded else { return }
        // Without the other side this is NIO looking for the end of the connection.
        if other == nil || other?.isWritable == true {
            context.read()
        } else {
            isReadPending = true
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, let other, other.isReadPending {
            other.isReadPending = false
            other.context?.read()
        }
        context.fireChannelWritabilityChanged()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case ChannelEvent.inputClosed:
            hasEnded = true
            other?.finish(.output)
        case is IdleStateHandler.IdleStateEvent:
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // After an end in good order the other side may still have much to send on,
        // to a peer that is slow.
        other?.finish(.all)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}
