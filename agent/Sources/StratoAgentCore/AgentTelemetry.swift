import Metrics
import StratoShared
import Tracing

/// What the agent measures about its own work (STR-462): how long convergence,
/// hypervisor and network calls and image fetches take, and how they end. The
/// calls and fetches also become spans of the trace they belong to (STR-463).
///
/// Everything goes through the process-wide swift-metrics and
/// swift-distributed-tracing facades. Until ``AgentTelemetryExporter`` installs
/// a backend, which happens only when the `[telemetry]` section names an
/// endpoint, each call here is a no-op.
///
/// Labels are closed sets. A workload, network or image ID never belongs in
/// one: every new ID would start a new series that Prometheus keeps.
public enum AgentTelemetry {
    public static let reconcileDuration = "strato_agent_reconcile_duration_seconds"
    public static let reconcileStepDuration = "strato_agent_reconcile_step_duration_seconds"
    public static let reconcileQueueDuration = "strato_agent_reconcile_queue_duration_seconds"
    public static let reconcileItems = "strato_agent_reconcile_items"
    public static let backendCallDuration = "strato_agent_backend_call_duration_seconds"
    public static let imageFetchDuration = "strato_agent_image_fetch_duration_seconds"
    public static let imageDownloadedBytes = "strato_agent_image_downloaded_bytes_total"

    /// Bucket bounds per duration metric. A stock histogram stops at ten
    /// seconds, where a healthy create of a large disk is only getting started.
    public static let histogramBuckets: [String: [Duration]] = [
        reconcileDuration: convergenceBuckets,
        reconcileStepDuration: convergenceBuckets,
        reconcileQueueDuration: convergenceBuckets,
        backendCallDuration: [5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000, 30_000, 60_000]
            .map { .milliseconds($0) },
        imageFetchDuration: [1, 2.5, 5, 10, 30, 60, 120, 300, 600, 1_800].map { .seconds($0) },
    ]

    private static let convergenceBuckets: [Duration] =
        [0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 300, 900, 1_800].map { .seconds($0) }

    // MARK: - Convergence

    /// How one pass, or one step of it, ended.
    public enum ReconcileOutcome: String, Sendable, CaseIterable {
        case ok
        case transient
        case permanent
        case blocked
        /// Waiting for another component. Not a failure, see ``FailureClassification``.
        case waiting
        /// Cut short by the agent stopping. No verdict on the workload (STR-488).
        case interrupted

        init(_ classification: FailureClassification) {
            self =
                switch classification {
                case .transient: .transient
                case .permanent: .permanent
                case .blocked: .blocked
                case .waitingOnDependency: .waiting
                }
        }

        var isFailure: Bool {
            switch self {
            case .ok, .waiting, .interrupted: false
            case .transient, .permanent, .blocked: true
            }
        }
    }

    static func recordReconcile(kind: WorkloadKind, outcome: ReconcileOutcome, elapsed: Duration) {
        record(
            reconcileDuration, elapsed,
            [("kind", kind.protocolValue), ("outcome", outcome.rawValue)])
    }

    static func recordReconcileStep(
        kind: WorkloadKind, step: ReconcileStep, outcome: ReconcileOutcome, elapsed: Duration
    ) {
        record(
            reconcileStepDuration, elapsed,
            [("kind", kind.protocolValue), ("step", step.metricLabel), ("outcome", outcome.rawValue)])
    }

    static func recordReconcileQueueWait(kind: WorkloadKind, elapsed: Duration) {
        record(reconcileQueueDuration, elapsed, [("kind", kind.protocolValue)])
    }

    /// Where the workloads this host still has work for are.
    public enum ReconcileItemState: String, Sendable, CaseIterable {
        case queued
        case running
        /// Stopped at a dependency; planned again when it may have landed.
        case waiting
        /// The last attempt failed. A retry of it also counts as queued or
        /// running, so this one stays up until an attempt succeeds.
        case failing
    }

    static let measuredKinds: [WorkloadKind] = [
        .vm, .sandbox, .volume, .volumeSnapshot, .vmCheckpoint, .sandboxSnapshot,
    ]

    /// Publishes every kind and state, zeros included, so a series that has
    /// drained says so instead of keeping its last value.
    static func recordReconcileItems(_ counts: [ReconcileItemState: [WorkloadKind: Int]]) {
        for state in ReconcileItemState.allCases {
            for kind in measuredKinds {
                Gauge(
                    label: reconcileItems,
                    dimensions: [("kind", kind.protocolValue), ("state", state.rawValue)]
                ).record(counts[state]?[kind] ?? 0)
            }
        }
    }

    // MARK: - Hypervisors and network

    public enum Backend: String, Sendable {
        case libvirt
        case firecracker
        /// OVN and Open vSwitch, reached through the network service.
        case network
    }

    public enum CallOutcome: String, Sendable {
        case ok
        /// The backend answered that the call does not apply, such as libvirt's
        /// "no such domain", or that it does not apply yet, such as a port whose
        /// switch another host has still to create. Callers act on that answer;
        /// it is not a fault.
        case refused
        case timeout
        case cancelled
        case error

        public init(_ error: any Error) {
            self =
                switch error {
                case is CancellationError: .cancelled
                case is StageBudgetError: .timeout
                case let error as any ClassifiableError
                where error.failureClassification == .waitingOnDependency:
                    .refused
                default: .error
                }
        }
    }

    public static func recordBackendCall(
        _ backend: Backend, operation: String, outcome: CallOutcome, elapsed: Duration
    ) {
        record(
            backendCallDuration, elapsed,
            [("backend", backend.rawValue), ("operation", operation), ("outcome", outcome.rawValue)])
        recordSpan("\(backend.rawValue) \(operation)", outcome: outcome, elapsed: elapsed)
    }

    /// Times one backend call, whichever way it ends.
    public static func timed<T>(
        _ backend: Backend,
        operation: String,
        classify: (any Error) -> CallOutcome = { CallOutcome($0) },
        _ body: () async throws -> T
    ) async rethrows -> T {
        let started = ContinuousClock.now
        do {
            let value = try await body()
            recordBackendCall(backend, operation: operation, outcome: .ok, elapsed: .now - started)
            return value
        } catch {
            recordBackendCall(
                backend, operation: operation, outcome: classify(error), elapsed: .now - started)
            throw error
        }
    }

    // MARK: - Images

    /// Where an image that was not in the cache came from, and what had to be
    /// done with it.
    public enum ImageSource: String, Sendable {
        /// A disk image or boot artifact from the control plane: downloaded and
        /// verified.
        case controlPlane = "control_plane"
        /// A sandbox image from an OCI registry: downloaded, unpacked and built
        /// into a root filesystem.
        case registry
    }

    static func recordImageFetch(
        _ source: ImageSource, outcome: CallOutcome, elapsed: Duration, downloadedBytes: Int64 = 0
    ) {
        record(
            imageFetchDuration, elapsed,
            [("source", source.rawValue), ("outcome", outcome.rawValue)])
        recordSpan("image fetch \(source.rawValue)", outcome: outcome, elapsed: elapsed) { span in
            span.attributes["strato.image.downloaded_bytes"] = downloadedBytes
        }
        if downloadedBytes > 0 {
            Counter(label: imageDownloadedBytes, dimensions: [("source", source.rawValue)])
                .increment(by: downloadedBytes)
        }
    }

    /// Adds a span for something that has just finished, below the current one.
    ///
    /// Without a current one there is nothing to add it to. The agent asks
    /// libvirt for statistics every few seconds, and each of those calls would
    /// otherwise be a trace of its own.
    private static func recordSpan(
        _ name: String, outcome: CallOutcome, elapsed: Duration,
        describe: (any Span) -> Void = { _ in }
    ) {
        guard let context = ServiceContext.current else { return }
        let end = DefaultTracerClock.now
        let nanoseconds = UInt64(max(0, elapsed / .nanoseconds(1)))
        let start = DefaultTracerClock.Timestamp(
            nanosecondsSinceEpoch: end.nanosecondsSinceEpoch - min(nanoseconds, end.nanosecondsSinceEpoch))
        let span = startSpan(name, context: context, ofKind: .client, at: start)
        span.attributes["strato.outcome"] = outcome.rawValue
        describe(span)
        if outcome == .error || outcome == .timeout { span.setStatus(.init(code: .error)) }
        span.end(at: end)
    }

    private static func record(_ label: String, _ elapsed: Duration, _ dimensions: [(String, String)]) {
        Timer(label: label, dimensions: dimensions).record(duration: elapsed)
    }
}

extension ReconcileStep {
    /// Spelled out rather than derived from the case name, because dashboards
    /// and rules select on it.
    var metricLabel: String {
        switch self {
        case .create: "create"
        case .adopt: "adopt"
        case .boot: "boot"
        case .pause: "pause"
        case .resume: "resume"
        case .resize: "resize"
        case .reconfigureNetworks: "reconfigure_networks"
        case .convergeGuestConfig: "converge_guest_config"
        case .shutdown: "shutdown"
        case .delete: "delete"
        case .attach: "attach"
        case .detach: "detach"
        case .throttle: "throttle"
        case .export: "export"
        case .reboot: "reboot"
        case .restore: "restore"
        }
    }
}
