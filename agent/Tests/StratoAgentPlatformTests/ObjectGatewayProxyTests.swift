import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing

@testable import StratoAgentCore

@Suite("Object gateway proxy")
struct ObjectGatewayProxyTests {
    /// Collects until the other end has sent everything, then answers with
    /// `reply`, if it has one, and closes.
    private final class Peer: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let reply: Int?
        let received: EventLoopPromise<Int>
        private let bytes = NIOLockedValueBox(0)

        init(reply: Int?, received: EventLoopPromise<Int>) {
            self.reply = reply
            self.received = received
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let count = unwrapInboundIn(data).readableBytes
            bytes.withLockedValue { $0 += count }
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            guard case ChannelEvent.inputClosed = event else { return }
            received.succeed(bytes.withLockedValue { $0 })
            let channel = context.channel
            guard let reply else { return channel.close(promise: nil) }
            channel.writeAndFlush(ByteBuffer(repeating: 7, count: reply)).whenComplete { _ in
                channel.close(promise: nil)
            }
        }

        func channelInactive(context: ChannelHandlerContext) { received.succeed(bytes.withLockedValue { $0 }) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
    }

    private struct Gateway {
        let channel: any Channel
        let address: ObjectGatewayAddress
        let received: EventLoopFuture<Int>
    }

    private let group = MultiThreadedEventLoopGroup.singleton
    private let network = UUID()

    private func gateway(replying reply: Int) async throws -> Gateway {
        let received = group.any().makePromise(of: Int.self)
        let channel = try await ServerBootstrap(group: group)
            .childChannelOption(.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { $0.pipeline.addHandler(Peer(reply: reply, received: received)) }
            .bind(host: "127.0.0.1", port: 0).get()
        // For when nobody connected.
        channel.closeFuture.whenComplete { _ in received.succeed(0) }
        let port = try #require(channel.localAddress?.port)
        return Gateway(
            channel: channel, address: .init(host: "localhost", port: port), received: received.futureResult)
    }

    private func guest(to port: Int) async throws -> (channel: any Channel, received: EventLoopFuture<Int>) {
        let received = group.any().makePromise(of: Int.self)
        let connected = ClientBootstrap(group: group)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .channelInitializer { $0.pipeline.addHandler(Peer(reply: nil, received: received)) }
            .connect(host: "127.0.0.1", port: port)
        connected.whenFailure { received.fail($0) }
        let channel = try await connected.get()
        return (channel, received.futureResult)
    }

    private func proxy(
        limits: ObjectGatewayProxy.Limits = .init(total: 8, perNetwork: 8), idleTimeout: TimeAmount = .seconds(30)
    ) -> ObjectGatewayProxy {
        ObjectGatewayProxy(
            group: group, port: 0, limits: limits, idleTimeout: idleTimeout, logger: Logger(label: "test"))
    }

    private func port(of proxy: ObjectGatewayProxy, for gateway: ObjectGatewayAddress) async throws -> Int {
        #expect(await proxy.converge([network: .init(address: "127.0.0.1", gateway: gateway)]) == [network])
        return try #require(await proxy.boundPort(for: network))
    }

    @Test("Everything arrives, in both directions, also after the guest has ended its own")
    func passesOn() async throws {
        let gateway = try await gateway(replying: 9_000_000)
        let proxy = proxy()
        let guest = try await guest(to: try await port(of: proxy, for: gateway.address))
        try await guest.channel.writeAndFlush(ByteBuffer(repeating: 1, count: 5_000_000)).get()
        try await guest.channel.close(mode: .output).get()
        #expect((try await gateway.received.get()) == 5_000_000)
        #expect((try await guest.received.get()) == 9_000_000)
        await proxy.converge([:])
        try await gateway.channel.close()
    }

    @Test("A guest that ends its side at once still gets its answer")
    func endsEarly() async throws {
        let gateway = try await gateway(replying: 10)
        let proxy = proxy()
        let port = try await port(of: proxy, for: gateway.address)
        let guest = try await guest(to: port)
        guest.channel.write(ByteBuffer(string: "GET /"), promise: nil)
        guest.channel.flush()
        guest.channel.close(mode: .output, promise: nil)
        #expect((try await gateway.received.get()) == 5)
        #expect((try await guest.received.get()) == 10)
        await proxy.converge([:])
        try await gateway.channel.close()
    }

    @Test("Connections beyond a network's share are refused, and room comes back")
    func limits() async throws {
        let gateway = try await gateway(replying: 1)
        let proxy = proxy(limits: .init(total: 3, perNetwork: 1))
        let port = try await port(of: proxy, for: gateway.address)
        let first = try await guest(to: port)
        try await Task.sleep(for: .milliseconds(200))
        let second = try await guest(to: port)
        #expect((try await second.received.get()) == 0)
        #expect(first.channel.isActive)

        try await first.channel.close()
        try await Task.sleep(for: .milliseconds(200))
        let third = try await guest(to: port)
        try await third.channel.close(mode: .output).get()
        #expect((try await third.received.get()) == 1)
        await proxy.converge([:])
        try await gateway.channel.close()
    }

    @Test("A connection on which nothing moves is closed")
    func idle() async throws {
        let gateway = try await gateway(replying: 1)
        let proxy = proxy(idleTimeout: .milliseconds(200))
        let guest = try await guest(to: try await port(of: proxy, for: gateway.address))
        #expect((try await guest.received.get()) == 0)
        await proxy.converge([:])
        try await gateway.channel.close()
    }

    @Test("A guest isn't left waiting for a gateway that isn't there")
    func unreachable() async throws {
        let gone = try await gateway(replying: 1)
        try await gone.channel.close()
        let proxy = proxy()
        let guest = try await guest(to: try await port(of: proxy, for: gone.address))
        #expect((try await guest.received.get()) == 0)
        await proxy.converge([:])
    }

    @Test("It listens for the networks that are wanted, and says for which it can't")
    func converges() async throws {
        let gateway = ObjectGatewayAddress(host: "localhost", port: 1)
        let (proxy, other) = (proxy(), UUID())
        let port = try await port(of: proxy, for: gateway)
        let routes: [UUID: ObjectGatewayProxy.Route] = [
            network: .init(address: "127.0.0.1", gateway: gateway),
            // Documentation addresses are on no host.
            other: .init(address: "192.0.2.1", gateway: gateway),
        ]
        #expect(await proxy.converge(routes) == [network])
        #expect(await proxy.boundPort(for: network) == port, "it stayed as it was")
        #expect(await proxy.converge([:]) == [])
        await #expect(throws: (any Error).self) { try await guest(to: port) }
    }

    @Test("The connections fit the descriptors that the agent may open")
    func fits() {
        #expect(ObjectGatewayProxy.Limits.fitting(descriptors: 1024) == .init(total: 256, perNetwork: 128))
        #expect(ObjectGatewayProxy.Limits.fitting(descriptors: 100) == .init(total: 64, perNetwork: 32))
        #expect(ObjectGatewayProxy.Limits.fitting(descriptors: .max) == .init(total: 2048, perNetwork: 1024))
    }

    @Test(
        "An endpoint gives a name and a port",
        arguments: [
            ("https://S3.example.com", ObjectGatewayAddress(host: "s3.example.com", port: 443)),
            ("http://s3.example.com.:7480/", ObjectGatewayAddress(host: "s3.example.com", port: 7480)),
            ("https://192.0.2.1", nil), ("https://[2001:db8::1]:443", nil), ("s3.example.com", nil),
        ])
    func addresses(endpoint: String, expected: ObjectGatewayAddress?) {
        #expect(ObjectGatewayAddress(endpoint) == expected)
    }
}
