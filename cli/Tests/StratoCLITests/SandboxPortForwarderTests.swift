import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import StratoShared
import Synchronization
import Testing
import WebSocketKit

@testable import StratoCLICore

@Suite("Sandbox port forwarding")
struct SandboxPortForwarderTests {
    @Test("Ports are given alone or with a local one")
    func mappings() throws {
        #expect(try PortMapping("3000") == PortMapping("3000:3000"))
        let mapping = try PortMapping("8080:80")
        #expect(mapping.local == 8080 && mapping.remote == 80)
        #expect(try PortMapping("0:80").local == 0)
        for bad in ["", "0", "80:0", "65536", "a", "1:2:3", ":80", "80:"] {
            #expect(throws: CLIError.self, "\(bad)") { try PortMapping(bad) }
        }
    }

    @Test("A client can finish sending and still read the answer")
    func halfClose() async throws {
        // Answers only once the client has sent everything.
        try await withForwarder { bytes in
            var received = Data()
            while let data = try await bytes.read() { received.append(data) }
            try await bytes.write(Data("\(received.count) bytes".utf8) + received.suffix(3))
        } test: { port, _ in
            let answer = try await exchange(port: port, send: Data(repeating: 65, count: 1_000_000))
            #expect(answer == Data("1000000 bytesAAA".utf8))
        }
    }

    @Test("Each local connection gets its own connection in the sandbox")
    func parallel() async throws {
        try await withForwarder { bytes in
            while let data = try await bytes.read() { try await bytes.write(data) }
        } test: { port, _ in
            try await withThrowingTaskGroup(of: Bool.self) { group in
                for index in 0..<20 {
                    group.addTask {
                        let sent = Data(repeating: UInt8(index), count: 50_000)
                        return try await exchange(port: port, send: sent) == sent
                    }
                }
                for try await matches in group { #expect(matches) }
            }
        }
    }

    @Test("A port that nothing listens on is reported, and forwarding goes on")
    func refused() async throws {
        try await withForwarder(serve: nil) { port, events in
            #expect(events.withLock { $0.first } == .nothingListening(remotePort: 3000))
            let answer = try await exchange(port: port, send: Data("hi".utf8))
            #expect(answer.isEmpty)
            let expected = SandboxPortForwarder.Event.connectionFailed(
                remotePort: 3000, message: "Nothing is listening on the port")
            // The connection closes just before the event arrives.
            for _ in 0..<500 where events.withLock({ $0.last != expected }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(events.withLock { $0.last } == expected)
        }
    }

    @Test("A refusal by the control plane stops the command")
    func forbidden() async throws {
        try await FakeControlPlane.run(status: .forbidden, serve: nil) { server in
            await #expect {
                try await forwarder(server).run([PortMapping("0:3000")]) { _ in }
            } throws: { error in
                guard case CLIError.api(status: 403, message: _) = error else { return false }
                return true
            }
        }
    }

    @Test("A local port in use comes with a suggestion")
    func portInUse() async throws {
        try await FakeControlPlane.run(serve: { _ in }) { server in
            await #expect {
                try await forwarder(server).run([PortMapping("\(server.port):3000")]) { _ in }
            } throws: { "\($0)".contains("3001:3000") }
        }
    }

    // MARK: -

    private func forwarder(_ server: FakeControlPlane) -> SandboxPortForwarder {
        SandboxPortForwarder(serverURL: server.url, sandboxID: "box") { .init(accessToken: "secret", signer: nil) }
    }

    /// Forwards a free local port to port 3000, which `serve` answers.
    private func withForwarder(
        serve: (@Sendable (FlowControlledStream) async throws -> Void)?,
        test: @escaping (_ port: Int, _ events: borrowing Mutex<[SandboxPortForwarder.Event]>) async throws -> Void
    ) async throws {
        try await FakeControlPlane.run(serve: serve) { server in
            let events = Mutex<[SandboxPortForwarder.Event]>([])
            let (ports, listening) = AsyncStream.makeStream(of: Int.self)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    defer { listening.finish() }
                    try await forwarder(server).run([PortMapping("0:3000")]) { event in
                        events.withLock { $0.append(event) }
                        if case .listening(let address, _) = event {
                            listening.yield(Int(address.split(separator: ":").last!)!)
                        }
                    }
                }
                var iterator = ports.makeAsyncIterator()
                let port = try #require(await iterator.next())
                try await test(port, events)
                group.cancelAll()
            }
        }
    }

    /// Sends everything, ends its side, and reads until the other side ends.
    private func exchange(port: Int, send: Data) async throws -> Data {
        let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .connect(host: "127.0.0.1", port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: channel,
                        configuration: .init(isOutboundHalfClosureEnabled: true))
                }
            }
        return try await channel.executeThenClose { inbound, outbound in
            async let received = {
                var all = Data()
                do { for try await buffer in inbound { all.append(contentsOf: buffer.readableBytesView) } } catch {}
                return all
            }()
            do {
                try await outbound.write(ByteBuffer(bytes: send))
                outbound.finish()
            } catch {}
            return await received
        }
    }
}

/// Speaks the control plane's side of `/api/sandboxes/box/ports/3000/connect`.
private struct FakeControlPlane: Sendable {
    let port: Int
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    static func run(
        status: HTTPResponseStatus? = nil,
        serve: (@Sendable (FlowControlledStream) async throws -> Void)?,
        _ test: (FakeControlPlane) async throws -> Void
    ) async throws {
        let channel = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let upgrader = NIOWebSocketServerUpgrader(
                        maxFrameSize: 1 << 20,
                        shouldUpgrade: { channel, head in
                            let accepted =
                                status == nil && head.uri == "/api/sandboxes/box/ports/3000/connect"
                                && head.headers["Authorization"] == ["Bearer secret"]
                            return channel.eventLoop.makeSucceededFuture(accepted ? [:] : nil)
                        },
                        upgradePipelineHandler: { channel, _ in
                            WebSocket.server(on: channel) { accept($0, serve: serve) }
                        })
                    let refuser = Refuser(status: status ?? .notFound)
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withServerUpgrade: (
                            upgraders: [upgrader],
                            completionHandler: { $0.pipeline.syncOperations.removeHandler(refuser, promise: nil) }
                        ))
                    try channel.pipeline.syncOperations.addHandler(refuser)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        do {
            try await test(FakeControlPlane(port: channel.localAddress!.port!))
        } catch {
            try await channel.close()
            throw error
        }
        try await channel.close()
    }

    private static func accept(
        _ websocket: WebSocket, serve: (@Sendable (FlowControlledStream) async throws -> Void)?
    ) {
        guard let serve else {
            websocket.send(try! SandboxPortFrame.error(.refused, message: "Nothing is listening on the port").text)
            _ = websocket.close()
            return
        }
        let bytes = FlowControlledStream(window: SandboxStreamLimits.window) { frame in
            switch frame {
            case .data(let data, let end):
                if !data.isEmpty { try await websocket.send([UInt8](data)) }
                if end { try await websocket.send(SandboxPortFrame.end.text) }
            case .window(let count): try await websocket.send(SandboxPortFrame.window(count).text)
            }
        }
        enum Received { case binary(Data), text(String) }
        let (frames, queue) = AsyncStream.makeStream(of: Received.self)
        websocket.onBinary { _, buffer in queue.yield(.binary(Data(buffer.readableBytesView))) }
        websocket.onText { _, text in queue.yield(.text(text)) }
        websocket.onClose.whenComplete { _ in queue.finish() }
        Task {
            for await frame in frames {
                switch frame {
                case .binary(let data): try await bytes.receive(data)
                case .text(let text):
                    switch try SandboxPortFrame(text: text) {
                    case .window(let count): try await bytes.receiveCredit(count)
                    case .end: try await bytes.receive(Data(), end: true)
                    case .connected, .error: break
                    }
                }
            }
            await bytes.close(error: CancellationError())
        }
        Task {
            try await websocket.send(SandboxPortFrame.connected.text)
            try await websocket.send(SandboxPortFrame.window(SandboxStreamLimits.window).text)
            try await serve(bytes)
            try await bytes.endWriting()
        }
    }
}

/// Answers a request that was not upgraded.
private final class Refuser: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    let status: HTTPResponseStatus
    init(status: HTTPResponseStatus) { self.status = status }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        context.write(wrapOutboundOut(.head(.init(version: .http1_1, status: status))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
