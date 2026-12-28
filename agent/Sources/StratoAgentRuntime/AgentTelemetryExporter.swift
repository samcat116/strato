import Logging
import Metrics
import OTel
import ServiceLifecycle
import StratoAgentCore
import StratoShared
import Tracing

#if os(Linux)
// Linked on Linux only, like every other use of it in this target.
import SwiftFirecracker
#endif

/// Sends what ``AgentTelemetry`` records to the collectors named in
/// `[telemetry]`: metrics (STR-462) and traces (STR-463).
///
/// Measuring is never a reason for the agent not to run: a backend that cannot
/// be built, a collector that is down and one that never comes up all leave the
/// agent working, with a line in its log.
///
/// A service of the agent's group (see `AgentLifecycle`), in which it comes
/// first and so stops last.
struct AgentTelemetryExporter: Service, CustomStringConvertible {
    /// How long a stopping agent waits for its last measurements to leave.
    static let flushSeconds = 3

    private let services: [any Service]
    private let logger: Logger

    var description: String { "telemetry-export" }

    /// Installs the process-wide backends. Call it once, before anything
    /// records, and before any HTTP client is built: a client keeps the tracer
    /// that it finds then. Exporting starts when the result runs.
    ///
    /// - Returns: Nil when the configuration asks for nothing, or when no
    ///   backend could be built.
    static func bootstrap(
        _ telemetry: AgentTelemetryConfig?, agentID: String, logger: Logger
    ) -> AgentTelemetryExporter? {
        guard let telemetry else { return nil }
        let configuration = configuration(telemetry, agentID: agentID, logger: logger)
        var services: [any Service] = []
        func install(_ signal: String, _ url: String?, _ bootstrap: () throws -> any Service) {
            guard let url else { return }
            do {
                services.append(try bootstrap())
                logger.info("Exporting agent \(signal)", metadata: ["endpoint": .string(url)])
            } catch {
                logger.error(
                    "Agent \(signal) are not exported; the agent continues without them",
                    metadata: ["error": .string("\(error)")])
            }
        }
        install("metrics", telemetry.metricsURL) {
            let backend = try OTel.makeMetricsBackend(configuration: configuration)
            MetricsSystem.bootstrap(backend.factory)
            return backend.service
        }
        install("traces", telemetry.tracesURL) {
            let backend = try OTel.makeTracingBackend(configuration: configuration)
            InstrumentationSystem.bootstrap(backend.factory)
            return backend.service
        }
        return services.isEmpty ? nil : AgentTelemetryExporter(services: services, logger: logger)
    }

    /// Adds `trace_id` and `span_id` to every line logged while a span is open,
    /// next to what `base` adds.
    static func loggingMetadata(
        _ base: Logger.MetadataProvider, telemetry: AgentTelemetryConfig?
    ) -> Logger.MetadataProvider {
        guard telemetry?.tracesURL != nil else { return base }
        return .multiplex([base, OTel.makeLoggingMetadataProvider()]) ?? base
    }

    init(services: [any Service], logger: Logger) {
        self.services = services
        self.logger = logger
    }

    /// Exports until graceful shutdown, then sends what was recorded since the
    /// last export, within ``flushSeconds``.
    func run() async {
        let group = ServiceGroup(services: services, logger: logger)
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask { [logger] in
                do {
                    // Shuts down with this task, whose group it inherits.
                    try await group.run()
                } catch {
                    logger.error("Agent telemetry export stopped", metadata: ["error": .string("\(error)")])
                }
                // Stays until asked to stop even after a failure: the agent's
                // group treats a service that returns early as failed.
                try? await gracefulShutdown()
            }
            tasks.addTask {
                guard (try? await gracefulShutdown()) != nil else { return }
                // Ends the export when the collector does not answer.
                try? await Task.sleep(for: .seconds(Self.flushSeconds))
            }
            await tasks.next()
            tasks.cancelAll()
        }
    }

    static func configuration(
        _ telemetry: AgentTelemetryConfig, agentID: String, logger: Logger
    ) -> OTel.Configuration {
        var configuration = OTel.Configuration.default
        configuration.serviceName = "strato-agent"
        // The agent's name rather than a new ID per process, which the logs use:
        // Prometheus turns this into `instance`, and a restart should continue
        // a series instead of starting another.
        configuration.resourceAttributes["service.instance.id"] = agentID
        configuration.resourceAttributes["service.version"] = BuildInfo.version
        if BuildInfo.gitSHA != "unknown" {
            configuration.resourceAttributes["vcs.revision"] = BuildInfo.gitSHA
        }
        configuration.diagnosticLogger = .custom(logger)
        configuration.logs.enabled = false
        configuration.metrics.durationHistogramBuckets = AgentTelemetry.histogramBuckets
        configuration.metrics.otlpExporter.protocol = .httpProtobuf
        configuration.traces.otlpExporter.protocol = .httpProtobuf
        if let url = telemetry.metricsURL { configuration.metrics.otlpExporter.endpoint = url }
        if let url = telemetry.tracesURL { configuration.traces.otlpExporter.endpoint = url }
        return configuration
    }
}

#if os(Linux)
extension AgentTelemetry {
    /// Observes every Firecracker API call of the clients it is given to.
    static let recordFirecrackerCall: FirecrackerAPICall.Observer = { call in
        let outcome: CallOutcome =
            switch call.outcome {
            case .succeeded: .ok
            case .failed(.timeout): .timeout
            case .rejected, .failed: .error
            }
        recordBackendCall(.firecracker, operation: call.name, outcome: outcome, elapsed: call.elapsed)
    }
}
#endif
