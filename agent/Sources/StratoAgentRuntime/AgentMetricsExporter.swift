import Logging
import Metrics
import OTel
import ServiceLifecycle
import StratoAgentCore
import StratoShared
import SwiftFirecracker

/// Sends what ``AgentTelemetry`` records to the collector named in `[telemetry]`
/// (STR-462).
///
/// Measuring is never a reason for the agent not to run: a backend that cannot
/// be built, a collector that is down and one that never comes up all leave the
/// agent working, with a line in its log.
struct AgentMetricsExporter: Sendable {
    /// How long a stopping agent waits for its last measurements to leave.
    static let flushSeconds = 3

    private let group: ServiceGroup
    private let running: Task<Void, Never>

    /// Installs the process-wide metrics backend and starts exporting. Call it
    /// once, before anything records.
    ///
    /// - Returns: Nil when the configuration asks for no metrics, or when no
    ///   backend could be built.
    static func start(
        _ telemetry: AgentTelemetryConfig?, agentID: String, logger: Logger
    ) -> AgentMetricsExporter? {
        guard let telemetry, telemetry.metricsEnabled else { return nil }
        do {
            let backend = try OTel.makeMetricsBackend(
                configuration: configuration(telemetry, agentID: agentID, logger: logger))
            MetricsSystem.bootstrap(backend.factory)
            logger.info(
                "Exporting agent metrics",
                metadata: ["endpoint": .string(telemetry.endpoint(forSignal: "metrics"))])
            return AgentMetricsExporter(service: backend.service, logger: logger)
        } catch {
            logger.error(
                "Agent metrics are not exported; the agent continues without them",
                metadata: ["error": .string("\(error)")])
            return nil
        }
    }

    init(service: any Service, logger: Logger) {
        let group = ServiceGroup(services: [service], logger: logger)
        self.group = group
        running = Task {
            do {
                try await group.run()
            } catch {
                logger.error("Agent metrics export stopped", metadata: ["error": .string("\(error)")])
            }
        }
    }

    /// Sends what was recorded since the last export, within ``flushSeconds``.
    func stop() async {
        await group.triggerGracefulShutdown()
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask { await running.value }
            tasks.addTask {
                try? await Task.sleep(for: .seconds(Self.flushSeconds))
                // Ends the wait above when the collector does not answer.
                running.cancel()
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
        configuration.traces.enabled = false
        configuration.metrics.durationHistogramBuckets = AgentTelemetry.histogramBuckets
        configuration.metrics.otlpExporter.protocol = .httpProtobuf
        configuration.metrics.otlpExporter.endpoint = telemetry.endpoint(forSignal: "metrics")
        return configuration
    }
}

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
