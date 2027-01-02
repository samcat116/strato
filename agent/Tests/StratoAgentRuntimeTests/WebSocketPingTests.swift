import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import StratoAgentCore
import StratoShared
import Testing
import WebSocketKit

@testable import StratoAgentRuntime

/// A replica that loses its power or its network closes nothing, so only
/// unanswered pings tell the agent that it has to connect again.
@Suite("Control plane connection pings", .timeLimit(.minutes(1)))
struct WebSocketPingTests {
    @Test("A control plane that goes silent loses the connection")
    func silentControlPlane() async throws {
        try await withConnection(answersPings: false) { client, generation in
            while await client.isCurrentConnection(generation) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await client.isConnected == false)
        }
    }

    @Test("A control plane that only answers pings keeps the connection")
    func quietControlPlane() async throws {
        try await withConnection(answersPings: true) { client, generation in
            try await Task.sleep(for: .seconds(5))
            #expect(await client.isCurrentConnection(generation))
        }
    }

    private func withConnection(
        answersPings: Bool,
        _ body: (StratoAgentRuntime.WebSocketClient, ControlPlaneWebSocketState.Generation) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let upgrader = NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
            upgradePipelineHandler: { channel, _ in
                // Without a handler the frames end in the pipeline, unanswered.
                answersPings ? WebSocket.server(on: channel) { _ in } : channel.eventLoop.makeSucceededVoidFuture()
            })
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in }))
            }.bind(host: "127.0.0.1", port: 0).get()
        let url = "ws://127.0.0.1:\(try #require(listener.localAddress?.port))/agent/ws"
        let logger = Logger(label: "websocket-ping-test")
        let agent = Agent(
            agentID: "ping-test", webSocketURL: url,
            configuration: runtimeTestConfiguration(
                path: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path,
                simulation: SimulationConfig(enabled: true), installMode: .supervisedBinary),
            logger: logger)
        // Long enough for a busy machine to connect and to answer in.
        let client = StratoAgentRuntime.WebSocketClient(
            url: url, agent: agent, logger: logger, pingInterval: .seconds(2),
            inboundContinuation: AsyncStream<ControlPlaneInboundFrame>.makeStream().continuation)
        let result: Result<Void, any Error>
        do {
            try await body(client, client.connect())
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await client.disconnect()
        await client.shutdown()
        try await listener.close()
        try await group.shutdownGracefully()
        try result.get()
    }
}
