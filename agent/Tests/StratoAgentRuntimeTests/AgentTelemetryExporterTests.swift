import Logging
import Metrics
import NIOCore
import NIOHTTP1
import NIOPosix
import OTel
import ServiceLifecycle
import StratoAgentCore
import Synchronization
import Testing
import Tracing

@testable import StratoAgentRuntime

@Suite("Agent telemetry exporter", .timeLimit(.minutes(1)))
struct AgentTelemetryExporterTests {
    /// Accepts every request the way an OTLP receiver does, and keeps it.
    private final class Collector: ChannelInboundHandler, Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        struct Request: Sendable {
            var path: String
            var body = ""
        }

        let requests: Mutex<[Request]> = .init([])

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                requests.withLock { $0.append(Request(path: head.uri)) }
            case .body(let buffer):
                // Protobuf, in which names and labels stay readable.
                let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
                requests.withLock { $0[$0.count - 1].body += text }
            case .end:
                let headers: HTTPHeaders = ["content-type": "application/x-protobuf", "content-length": "0"]
                context.write(
                    wrapOutboundOut(.head(.init(version: .http1_1, status: .ok, headers: headers))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            }
        }
    }

    private func listen() async throws -> (Collector, any Channel) {
        let collector = Collector()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap { channel.pipeline.addHandler(collector) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return (collector, listener)
    }

    /// Runs the exporter in a group, as the agent does.
    ///
    /// - Returns: What shuts that group down and waits for it.
    private func run(_ exporter: AgentTelemetryExporter) -> @Sendable () async -> Void {
        let group = ServiceGroup(services: [exporter], logger: Logger(label: "test") { _ in SwiftLogNoOpLogHandler() })
        let running = Task { try? await group.run() }
        return {
            await group.triggerGracefulShutdown()
            await running.value
        }
    }

    private func start(port: Int) throws -> (factory: any MetricsFactory, stop: @Sendable () async -> Void) {
        let logger = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
        let telemetry = try AgentTelemetryConfig(otlpEndpoint: "http://127.0.0.1:\(port)")
        var configuration = AgentTelemetryExporter.configuration(telemetry, agentID: "hv-1", logger: logger)
        configuration.metrics.exportInterval = .seconds(1)
        let backend = try OTel.makeMetricsBackend(configuration: configuration)
        return (backend.factory, run(AgentTelemetryExporter(services: [backend.service], logger: logger)))
    }

    @Test("Stopping sends what was measured, named after the agent, to the collector's metrics path")
    func stopDeliversMeasurements() async throws {
        let (collector, listener) = try await listen()
        let (factory, stop) = try start(port: try #require(listener.localAddress?.port))

        // A first export shows that the exporter runs. What is recorded right
        // after it is still waiting for the next one when the agent stops.
        withMetricsFactory(factory) {
            AgentTelemetry.recordBackendCall(.network, operation: "attach", outcome: .ok, elapsed: .zero)
        }
        while collector.requests.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        withMetricsFactory(factory) {
            AgentTelemetry.recordBackendCall(
                .libvirt, operation: "create", outcome: .ok, elapsed: .milliseconds(40))
        }
        await stop()
        try await listener.close()

        let request = try #require(collector.requests.withLock { $0.last })
        #expect(request.path == "/v1/metrics")
        for expected in [AgentTelemetry.backendCallDuration, "libvirt", "create", "strato-agent", "hv-1"] {
            #expect(request.body.contains(expected))
        }
    }

    @Test("Spans continue the control plane's trace, reach the traces receiver and mark the log")
    func tracesAreDelivered() async throws {
        let (collector, listener) = try await listen()
        let logger = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
        let port = try #require(listener.localAddress?.port)
        let telemetry = try AgentTelemetryConfig(
            otlpEndpoint: nil, tracesEndpoint: "http://127.0.0.1:\(port)")
        var configuration = AgentTelemetryExporter.configuration(telemetry, agentID: "hv-1", logger: logger)
        configuration.traces.batchSpanProcessor.scheduleDelay = .milliseconds(100)
        let backend = try OTel.makeTracingBackend(configuration: configuration)
        let stop = run(AgentTelemetryExporter(services: [backend.service], logger: logger))

        struct Header: Extractor {
            func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
        }
        let traceID = "4bf92f3577b34da6a3ce929d0e0e4736"
        var context = ServiceContext.topLevel
        backend.factory.extract(
            ["traceparent": "00-\(traceID)-00f067aa0ba902b7-01"], into: &context, using: Header())
        let base = Logger.MetadataProvider { ["strato.agent.name": "hv-1"] }
        let logged = backend.factory.withSpan("reconcile vm", context: context, ofKind: .consumer) { _ in
            AgentTelemetryExporter.loggingMetadata(base, telemetry: telemetry).get()
        }
        #expect(logged["trace_id"] == "\(traceID)")
        #expect(logged["span_id"] != nil)
        #expect(logged["strato.agent.name"] == "hv-1")

        while collector.requests.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        await stop()
        try await listener.close()

        let request = try #require(collector.requests.withLock { $0.first })
        #expect(request.path == "/v1/traces")
        for expected in ["reconcile vm", "strato-agent", "hv-1"] { #expect(request.body.contains(expected)) }
    }

    @Test("A collector that never answers does not hold up a stopping agent")
    func stopIsBounded() async throws {
        // Accepts connections and says nothing on them.
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let (factory, stop) = try start(port: try #require(listener.localAddress?.port))
        withMetricsFactory(factory) {
            AgentTelemetry.recordBackendCall(.network, operation: "attach", outcome: .ok, elapsed: .zero)
        }
        // Past the first export, which is now waiting for its answer.
        try await Task.sleep(for: .milliseconds(1_200))

        let elapsed = await ContinuousClock().measure { await stop() }
        #expect(elapsed < .seconds(AgentTelemetryExporter.flushSeconds + 3))
        try await listener.close()
    }
}
