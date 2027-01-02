import Foundation
import Metrics
import StratoShared
import Tracing

/// Central definitions for the operational metrics surfaced for production
/// observability and alerting. Routing all emission through these helpers keeps
/// metric names and label keys consistent across call sites.
///
/// These use the swift-metrics facade. When OpenTelemetry is bootstrapped
/// (`OTEL_METRICS_ENABLED=true`, see `configure.swift`) the facade is backed by
/// the OTLP exporter; otherwise swift-metrics defaults to a no-op backend and
/// every call here is a cheap no-op — so call sites need no feature gating.
///
/// See `docs/deployment/observability.md` for the alert runbook built on these.
enum Telemetry {
    static func outsideOIDCExchangeRefused(reason: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_outside_oidc_exchange_refusals_total",
            dimensions: [("reason", reason)], count: 1, factory: factory)
    }

    static func coordinationStoreUnavailable(_ unavailable: Bool, factory: (any MetricsFactory)? = nil) {
        recordGauge(label: "strato_coordination_store_unavailable", value: unavailable ? 1 : 0, factory: factory)
    }

    static func coordinationFailOpen(operation: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_coordination_fail_open_total", dimensions: [("operation", operation)], count: 1,
            factory: factory
        )
    }

    /// Replica-local workload log pressure. Dimensions are resource kind and
    /// bounded loss cause only; no workload/agent IDs or backend URLs.
    static func recordWorkloadLogQueue(kind: String, count: Int, bytes: Int, factory: (any MetricsFactory)? = nil) {
        let dimensions = [("kind", kind)]
        recordGauge(
            label: "strato_workload_log_queue_depth", dimensions: dimensions, value: Double(count), factory: factory)
        recordGauge(
            label: "strato_workload_log_queue_bytes", dimensions: dimensions, value: Double(bytes), factory: factory)
    }

    static func workloadLogsDropped(kind: String, reason: String, count: Int, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_workload_log_dropped_total", dimensions: [("kind", kind), ("reason", reason)],
            count: count, factory: factory)
    }

    static func workloadLogPushFailed(kind: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_workload_log_push_failures_total", dimensions: [("kind", kind)], count: 1, factory: factory)
    }

    static func workloadLogBatchCompleted(kind: String, elapsed: Duration, factory: (any MetricsFactory)? = nil) {
        let timer =
            if let factory {
                Timer(
                    label: "strato_workload_log_batch_duration_seconds", dimensions: [("kind", kind)], factory: factory)
            } else {
                Timer(label: "strato_workload_log_batch_duration_seconds", dimensions: [("kind", kind)])
            }
        timer.recordSeconds(elapsed.asSeconds)
    }

    /// Replica-local interactive (console and exec) pressure: attached
    /// sessions and browser output queued or in flight. Dimensions are bounded
    /// enums only; no session, VM, or user IDs.
    static func recordInteractiveSessionPressure(
        sessions: Int, queuedBytes: Int, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(label: "strato_interactive_sessions", value: Double(sessions), factory: factory)
        recordGauge(label: "strato_interactive_output_queued_bytes", value: Double(queuedBytes), factory: factory)
    }

    /// Byte streams into sandboxes open on this replica: forwarded ports.
    static func recordSandboxStreams(_ count: Int, factory: (any MetricsFactory)? = nil) {
        recordGauge(label: "strato_sandbox_streams", value: Double(count), factory: factory)
    }

    /// A stream refused because the replica, the agent or the sandbox already
    /// has as many as it may.
    static func sandboxStreamRefused(limit: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_sandbox_stream_refusals_total", dimensions: [("limit", limit)], count: 1, factory: factory)
    }

    /// Browser-bound console and exec bytes queued or in flight on this
    /// replica. Published on every reservation and release, so a stalled
    /// browser's backlog is visible while it builds and clears once it drains.
    static func recordInteractiveQueuedBytes(_ queuedBytes: Int, factory: (any MetricsFactory)? = nil) {
        recordGauge(label: "strato_interactive_output_queued_bytes", value: Double(queuedBytes), factory: factory)
    }

    /// A new console or exec session refused by the replica-wide ceiling.
    static func interactiveSessionRefused(kind: String, reason: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_interactive_session_refusals_total", dimensions: [("kind", kind), ("reason", reason)],
            count: 1, factory: factory)
    }

    /// An attached session closed because its browser could not keep up with
    /// output, or a browser write failed.
    static func interactiveOutputAborted(kind: String, reason: String, factory: (any MetricsFactory)? = nil) {
        incrementCounter(
            label: "strato_interactive_output_aborts_total", dimensions: [("kind", kind), ("reason", reason)],
            count: 1, factory: factory)
    }

    enum SecurityRecordStream: String, CaseIterable, Sendable {
        case audit
        case iamDecision = "iam_decision"
    }

    enum SecurityRecordLossCause: String, CaseIterable, Sendable {
        case queueCountLimit = "queue_count_limit"
        case queueByteLimit = "queue_byte_limit"
        case recordTooLarge = "record_too_large"
        case deliveryFailure = "delivery_failure"
        case incompleteShutdown = "incomplete_shutdown"
    }

    enum SecurityRecordDestination: String, CaseIterable, Sendable {
        case all
        case database
        case log
        case loki
        case webhook
    }

    /// Count security records dropped from at least one configured destination,
    /// or whose delivery could not be confirmed before shutdown. Every
    /// dimension is a bounded enum: event types, request paths, subjects, and
    /// backend URLs never become metric labels.
    static func securityRecordsLost(
        stream: SecurityRecordStream,
        cause: SecurityRecordLossCause,
        destination: SecurityRecordDestination,
        count: Int = 1,
        factory: (any MetricsFactory)? = nil
    ) {
        incrementCounter(
            label: "strato_security_records_lost_total",
            dimensions: [
                ("stream", stream.rawValue),
                ("cause", cause.rawValue),
                ("destination", destination.rawValue),
            ],
            count: count,
            factory: factory)
    }

    /// Bounded durable outcomes from processing a claimed delivery. A retryable
    /// endpoint or transport failure is `failed`; `dead` means either the final
    /// attempt failed or the subscription was disabled before a POST began.
    enum WebhookDeliveryResult: String, CaseIterable, Sendable {
        case succeeded
        case failed
        case dead
    }

    // MARK: - PostgreSQL advisory locks (STR-275)

    /// One successful lock acquisition and the time spent waiting for it.
    /// Namespace is the only dimension: resource identifiers would create an
    /// unbounded time series at exactly the fleet sizes this signal diagnoses.
    static func advisoryLockAcquired(
        namespace: AdvisoryLockNamespace,
        waitSeconds: Double,
        factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("namespace", namespace.name)]
        if let factory {
            Counter(
                label: "strato_advisory_lock_acquisitions_total",
                dimensions: dimensions,
                factory: factory
            ).increment()
            Timer(
                label: "strato_advisory_lock_wait_duration_seconds",
                dimensions: dimensions,
                factory: factory
            ).recordSeconds(waitSeconds)
        } else {
            Counter(
                label: "strato_advisory_lock_acquisitions_total",
                dimensions: dimensions
            ).increment()
            Timer(
                label: "strato_advisory_lock_wait_duration_seconds",
                dimensions: dimensions
            ).recordSeconds(waitSeconds)
        }
    }

    /// A session lock could not be confirmed released. This is a counter, not
    /// a gauge: the paired critical log carries the object id/digest needed to
    /// investigate without putting either into metric labels.
    static func advisoryLockReleaseFailed(
        namespace: AdvisoryLockNamespace,
        factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("namespace", namespace.name)]
        if let factory {
            Counter(
                label: "strato_advisory_lock_release_failures_total",
                dimensions: dimensions,
                factory: factory
            ).increment()
        } else {
            Counter(
                label: "strato_advisory_lock_release_failures_total",
                dimensions: dimensions
            ).increment()
        }
    }

    /// The two request shapes the desired-state endpoint accepts. Keeping the
    /// metric dimension typed prevents validators or other request data from
    /// becoming labels and bounds the series to these two values.
    enum DesiredStatePollMode: String, CaseIterable, Sendable {
        case conditional
        case unconditional

        static func from(ifNoneMatch: String?) -> Self {
            ifNoneMatch == nil ? .unconditional : .conditional
        }
    }

    /// Retire the UUID-labelled gauge when its subscription is deleted. The
    /// OpenTelemetry backend retains attribute sets until `destroy()` is called;
    /// explicitly unregistering prevents unbounded cardinality and a phantom
    /// last non-zero value after the row is cascade-deleted.
    static func removeWebhookDeliverySubscriptionQueueMetric(
        subscriptionID: UUID,
        factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("subscription_id", subscriptionID.uuidString)]
        let gauge =
            if let factory {
                Gauge(
                    label: "strato_webhook_delivery_subscription_pending",
                    dimensions: dimensions,
                    factory: factory)
            } else {
                Gauge(
                    label: "strato_webhook_delivery_subscription_pending",
                    dimensions: dimensions)
            }
        gauge.record(0)
        gauge.destroy()
    }

    /// Bounded outcomes emitted by the desired-state endpoint.
    enum DesiredStatePollOutcome: String, CaseIterable, Sendable {
        case served
        case notModified = "not_modified"
        case assemblyBudgetExhausted = "assembly_budget_exhausted"
        case parkRefused = "park_refused"
    }

    // MARK: - Desired-state ordering (STR-125)

    /// A background writer reached a resource after another desired-state
    /// mutation had already advanced it. The guarded writer drops or re-decides
    /// that stale work instead of overwriting the newer intent.
    static func desiredStateWriteConflict(resourceKind: String, writer: String) {
        Counter(
            label: "strato_desired_state_write_conflicts_total",
            dimensions: [("resource_kind", resourceKind), ("writer", writer)]
        ).increment()
    }

    // MARK: - Webhook delivery (STR-264)

    /// Record one cluster-wide snapshot of the durable webhook outbox.
    ///
    /// `subscriptionIDs` must contain every live subscription, including those
    /// with no pending rows. Missing entries in `pendingBySubscription` are
    /// recorded as zero so a recovered subscription's gauge does not retain its
    /// previous backlog forever. Counts supplied for a subscription absent from
    /// `subscriptionIDs` are still recorded, which keeps the snapshot useful if
    /// a subscription is deleted concurrently with the database query.
    ///
    /// Every replica observes the same PostgreSQL queue. Dashboards therefore
    /// aggregate these gauges with `max`, not `sum`, across replica instances.
    static func recordWebhookDeliveryQueue(
        pendingCount: Int,
        oldestPendingAgeSeconds: Double?,
        droppedCount: Int,
        lastDroppedAt: Date?,
        subscriptionIDs: [UUID],
        pendingBySubscription: [UUID: Int],
        factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_webhook_delivery_pending",
            value: Double(max(pendingCount, 0)),
            factory: factory)
        recordGauge(
            label: "strato_webhook_delivery_oldest_pending_age_seconds",
            value: max(oldestPendingAgeSeconds ?? 0, 0),
            factory: factory)
        // This is derived from committed, retained `dropped` rows rather than
        // incremented in the admission transaction. It therefore cannot claim
        // a drop that later rolls back.
        recordGauge(
            label: "strato_webhook_delivery_dropped",
            value: Double(max(droppedCount, 0)),
            factory: factory)
        // The count can fall while deliveries are being dropped, because old
        // rows leave the history. This moves forward with every drop, and back
        // only when somebody redelivers the newest dropped delivery.
        recordGauge(
            label: "strato_webhook_delivery_last_dropped_timestamp_seconds",
            value: lastDroppedAt?.timeIntervalSince1970 ?? 0,
            factory: factory)

        let observedSubscriptionIDs = Set(subscriptionIDs).union(pendingBySubscription.keys)
        for subscriptionID in observedSubscriptionIDs.sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            recordGauge(
                label: "strato_webhook_delivery_subscription_pending",
                dimensions: [("subscription_id", subscriptionID.uuidString)],
                value: Double(max(pendingBySubscription[subscriptionID] ?? 0, 0)),
                factory: factory)
        }
    }

    /// Count HTTP delivery attempts. Callers may aggregate a pass and increment
    /// once; retryable failures remain queued, so this is endpoint work rate
    /// rather than terminal queue drain.
    static func webhookDeliveryAttempted(
        count: Int = 1,
        factory: (any MetricsFactory)? = nil
    ) {
        incrementCounter(
            label: "strato_webhook_delivery_attempts_total",
            count: count,
            factory: factory)
    }

    /// Count the mutually-exclusive durable result of processing a claimed row.
    /// `dead` includes both an exhausted HTTP attempt and a row parked because
    /// its subscription was disabled; use the separate attempt counter for the
    /// actual HTTP request rate.
    static func webhookDeliveryFinished(
        result: WebhookDeliveryResult,
        count: Int = 1,
        factory: (any MetricsFactory)? = nil
    ) {
        incrementCounter(
            label: "strato_webhook_delivery_results_total",
            dimensions: [("result", result.rawValue)],
            count: count,
            factory: factory)
    }

    // MARK: - Image storage durability (STR-367, STR-369)

    /// Outstanding image byte cleanups, and how many of them have failed at
    /// least once. A `failing` count that stays above zero means the object
    /// store is refusing deletes and bytes are accumulating.
    static func recordImageObjectDeletionBacklog(
        pending: Int, failing: Int, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(label: "strato_image_object_deletions_pending", value: Double(pending), factory: factory)
        recordGauge(label: "strato_image_object_deletions_failing", value: Double(failing), factory: factory)
    }

    /// URL imports picked up again after their worker went away (`resumed`),
    /// or failed because they were interrupted too many times (`abandoned`).
    static func imageImportsRecovered(
        outcome: String, count: Int, factory: (any MetricsFactory)? = nil
    ) {
        incrementCounter(
            label: "strato_image_import_recoveries_total",
            dimensions: [("outcome", outcome)],
            count: count,
            factory: factory)
    }

    // MARK: - Agent lifecycle

    /// An agent successfully (re)registered with the control plane.
    static func agentConnected() {
        Counter(label: "strato_agent_connections_total").increment()
    }

    /// An agent connection went away. `reason` distinguishes the cause:
    /// `connection_closed` (socket dropped), `unregister` (graceful shutdown),
    /// or `stale` (heartbeats stopped, swept by the monitor).
    static func agentDisconnected(reason: String) {
        Counter(label: "strato_agent_disconnections_total", dimensions: [("reason", reason)]).increment()
    }

    /// A registration attempt was rejected. `reason` is e.g. `register_error`,
    /// `unsupported_protocol`, `organization_scope_mismatch`,
    /// `missing_organization_scope`, or `same_named_networks_unsupported`.
    static func agentRegistrationFailed(reason: String) {
        Counter(label: "strato_agent_registration_failures_total", dimensions: [("reason", reason)]).increment()
    }

    /// Failed to encode or send a message to an agent over its WebSocket. `kind`
    /// distinguishes which response path failed: `message`, `success`, or `error`.
    static func agentSendFailed(kind: String) {
        Counter(label: "strato_agent_send_failures_total", dimensions: [("kind", kind)]).increment()
    }

    /// Per-agent connection state: `1` while the agent is online, `0` while it
    /// isn't. This is the durable, alertable signal: unlike the staleness gauge it
    /// keeps reporting `0` for as long as the agent is gone, so an alert like
    /// `strato_agent_up == 0 for 5m` actually fires, and the `agent` label
    /// identifies exactly which node is down.
    ///
    /// Only `AgentMaintenanceLoop.recordFleetState` calls this. A gauge lives
    /// in one replica's memory, so writing it where a connection opens or closes
    /// would lose a down agent at a restart and leave another replica's `1` behind.
    static func recordAgentUp(agentName: String, up: Bool, factory: (any MetricsFactory)? = nil) {
        recordGauge(
            label: "strato_agent_up", dimensions: [("agent", agentName)], value: up ? 1 : 0, factory: factory)
    }

    static func removeAgentUp(agentName: String, factory: (any MetricsFactory)? = nil) {
        destroyGauge(label: "strato_agent_up", dimensions: [("agent", agentName)], factory: factory)
    }

    /// When this replica last read `strato_agent_up` and
    /// `strato_site_network_controller_up` from the database, by the database's
    /// clock. A replica that loses the database keeps
    /// exporting what it read last, so alerts pass over one where this stands still.
    static func recordFleetStateRead(at date: Date, factory: (any MetricsFactory)? = nil) {
        recordGauge(
            label: "strato_fleet_state_read_timestamp_seconds", value: date.timeIntervalSince1970,
            factory: factory)
    }

    /// How long one step of a pass of ``AgentMaintenanceLoop`` took.
    static func recordMaintenanceStage(_ stage: String, took: Duration, factory: (any MetricsFactory)? = nil) {
        let label = "strato_maintenance_stage_duration_seconds"
        let timer =
            if let factory {
                Timer(label: label, dimensions: [("stage", stage)], factory: factory)
            } else {
                Timer(label: label, dimensions: [("stage", stage)])
            }
        timer.recordSeconds(took.asSeconds)
    }

    /// How much later than planned a pass of ``AgentMaintenanceLoop`` started.
    static func recordMaintenanceDelay(schedule: String, late: Duration, factory: (any MetricsFactory)? = nil) {
        recordGauge(
            label: "strato_maintenance_delay_seconds", dimensions: [("schedule", schedule)],
            value: max(0, late.asSeconds), factory: factory)
    }

    /// Observed-state reports that wait on this replica, over all agents.
    static func recordWaitingReports(
        count: Int, bytes: Int, oldestAge: Duration, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(label: "strato_observed_reports_waiting", value: Double(count), factory: factory)
        recordGauge(label: "strato_observed_reports_waiting_bytes", value: Double(bytes), factory: factory)
        recordGauge(
            label: "strato_observed_reports_oldest_waiting_seconds", value: oldestAge / .seconds(1), factory: factory)
    }

    /// A report came in while too many were waiting. `merged`: it replaced one of
    /// them. `refused`: the agent was disconnected.
    static func observedReportOverload(action: String) {
        Counter(label: "strato_observed_reports_overload_total", dimensions: [("action", action)]).increment()
    }

    /// Seconds since an agent's last heartbeat, recorded per agent each monitoring
    /// cycle *while the agent is still connected*. A secondary signal for spotting
    /// heartbeats that are slowing before the 60s sweep removes the agent; once
    /// swept it stops updating, so alert on `strato_agent_up` for hard-down detection.
    static func recordHeartbeatStaleness(agentName: String, seconds: Double) {
        Gauge(label: "strato_agent_heartbeat_staleness_seconds", dimensions: [("agent", agentName)]).record(seconds)
    }

    /// Signed PostgreSQL-minus-replica wall-clock offset. Positive means the
    /// database is ahead. Every replica records its own series through the
    /// telemetry resource's process/instance attributes.
    static func recordControlPlaneClockOffset(
        seconds: Double,
        factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "control_plane_clock_offset_seconds",
            value: seconds,
            factory: factory)
    }

    /// Latest feature dependency state. Counters are reported as gauges because
    /// the agent owns their monotonicity across control-plane replicas.
    static func recordDependency(
        agentName: String,
        observation: NodeDependencyObservation,
        receivedAt: Date,
        at instant: ClusterInstant,
        factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("agent", agentName), ("dependency", observation.id.protocolValue)]
        let available = observation.allowsNewWork(
            receivedAt: receivedAt,
            at: instant.date,
            staleAfter: Agent.dependencyObservationStaleAfter)
        recordDependencyAvailability(
            dimensions: dimensions, available: available, factory: factory)
        Gauge(label: "strato_agent_dependency_consecutive_failures", dimensions: dimensions)
            .record(Int64(observation.consecutiveFailures))
        Gauge(label: "strato_agent_dependency_remediation_count", dimensions: dimensions)
            .record(Int64(observation.remediationCount))
        Gauge(label: "strato_agent_dependency_restart_count", dimensions: dimensions)
            .record(Int64(observation.restartCount))
    }

    /// Clear every dependency availability series when an agent goes offline.
    /// A gauge otherwise retains its last healthy value forever because no
    /// further heartbeat will arrive to update it.
    static func recordDependenciesUnavailable(
        agentName: String,
        observations: [NodeDependencyObservation],
        factory: (any MetricsFactory)? = nil
    ) {
        for observation in observations {
            recordDependencyAvailability(
                dimensions: [("agent", agentName), ("dependency", observation.id.protocolValue)],
                available: false,
                factory: factory)
        }
    }

    /// Clear availability series that disappeared from a successful
    /// re-registration before the previous snapshot is discarded.
    static func recordRemovedDependenciesUnavailable(
        agentName: String,
        previousObservations: [NodeDependencyObservation],
        currentObservations: [NodeDependencyObservation],
        factory: (any MetricsFactory)? = nil
    ) {
        let currentIDs = Set(currentObservations.map { $0.id.protocolValue })
        recordDependenciesUnavailable(
            agentName: agentName,
            observations: previousObservations.filter { !currentIDs.contains($0.id.protocolValue) },
            factory: factory)
    }

    private static func recordDependencyAvailability(
        dimensions: [(String, String)],
        available: Bool,
        factory: (any MetricsFactory)?
    ) {
        let gauge =
            if let factory {
                Gauge(
                    label: "strato_agent_dependency_available",
                    dimensions: dimensions,
                    factory: factory)
            } else {
                Gauge(label: "strato_agent_dependency_available", dimensions: dimensions)
            }
        gauge.record(available ? 1 : 0)
    }

    /// Whether a site's designated network controller can author its topology:
    /// `1` while it can, `0` while it is offline or unable to, or while a site
    /// with overlay-capable hosts has none (issue #833). The highest-value alert
    /// in this area — one node going quiet stalls *every* new networked workload
    /// in its site, and this fires before an operator sees the first refusal.
    /// Alert on `strato_site_network_controller_up == 0`. Like `strato_agent_up`,
    /// written only by `AgentMaintenanceLoop.recordFleetState`.
    static func recordSiteNetworkControllerUp(
        site: String, up: Bool, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_site_network_controller_up", dimensions: [("site", site)], value: up ? 1 : 0,
            factory: factory)
    }

    static func removeSiteNetworkControllerUp(site: String, factory: (any MetricsFactory)? = nil) {
        destroyGauge(label: "strato_site_network_controller_up", dimensions: [("site", site)], factory: factory)
    }

    // MARK: - Agent auto-update (issue #434)

    /// The rollout sweep assigned an agent its target version.
    static func agentAutoUpdateAssigned() {
        Counter(label: "strato_agent_auto_update_assignments_total").increment()
    }

    /// An assigned agent re-registered at its target version.
    static func agentAutoUpdateConverged() {
        Counter(label: "strato_agent_auto_update_converged_total").increment()
    }

    /// An assigned update failed terminally, halting the rollout. `reason`
    /// distinguishes `agent_reported` (the agent pushed the real error) from
    /// `health_budget` (the agent went silent past its budget) and `host_setup`
    /// (the agent is there, but its host's setup didn't finish).
    static func agentAutoUpdateFailed(reason: String) {
        Counter(label: "strato_agent_auto_update_failures_total", dimensions: [("reason", reason)]).increment()
    }

    /// An assigned agent stayed blocked past the health budget; the rollout
    /// parked it (assignment kept, advancement no longer waits on it).
    static func agentAutoUpdateParked() {
        Counter(label: "strato_agent_auto_update_parked_total").increment()
    }

    // MARK: - Mutations

    static let mutationDurationMetric = "strato_mutation_duration_seconds"

    /// An accepted mutation reached its verdict: the time a user waited, from
    /// the request to the state it asked for. For a VM or sandbox that is asked
    /// to run, `create` is request to running.
    ///
    /// Both dimensions beside `outcome` are closed enums. `kind` says `vm`, like
    /// the agent's own metrics, rather than the ledger's `virtual_machine`.
    static func mutationSettled(_ request: ResourceEvent, succeeded: Bool, at instant: Date = Date()) {
        guard let requestedAt = request.createdAt else { return }
        let kind = request.resourceKind == .virtualMachine ? "vm" : request.resourceKind.rawValue
        CommittedTelemetry.record {
            recordTimer(
                label: mutationDurationMetric,
                dimensions: [
                    ("kind", kind), ("mutation", request.mutation.rawValue),
                    ("outcome", succeeded ? "succeeded" : "failed"),
                ],
                // The request may have been stamped by a replica whose clock runs
                // slightly ahead of this one.
                elapsed: .seconds(max(0, instant.timeIntervalSince(requestedAt))), factory: nil)
            // The same wait as a span of the request's trace. It ends well after the
            // request's own span, which covers only the time until the 202.
            guard let context = TraceContext.context(of: request.traceparent) else { return }
            let span = startSpan(
                "converge \(kind) \(request.mutation.rawValue)", context: context, ofKind: .internal,
                at: DefaultTracerClock.Timestamp(requestedAt))
            span.attributes["strato.workload.kind"] = kind
            span.attributes["strato.workload.id"] = request.resourceID.uuidString
            span.attributes["strato.outcome"] = succeeded ? "succeeded" : "failed"
            if !succeeded { span.setStatus(.init(code: .error)) }
            span.end(at: DefaultTracerClock.Timestamp(max(instant, requestedAt)))
        }
    }

    // MARK: - VM health

    /// A VM transitioned into the `.error` state. `reason` records which mechanism
    /// caught it: `reconciliation` (missing from an agent heartbeat),
    /// `convergence_failed` (the agent reported a failure at the current
    /// generation), `stuck_convergence` (the convergence deadline passed
    /// unconverged), or `mutation_failed` (the accept path's background dispatch
    /// threw). `stuck_transition` and `stuck_operation` went with the
    /// stuck-operation sweep in STR-152.
    static func vmEnteredError(reason: String) {
        CommittedTelemetry.record {
            Counter(label: "strato_vm_errors_total", dimensions: [("reason", reason)]).increment()
        }
    }

    /// The sandbox counterpart of ``vmEnteredError(reason:)``, with the same
    /// reasons.
    static func sandboxEnteredError(reason: String) {
        CommittedTelemetry.record {
            Counter(label: "strato_sandbox_errors_total", dimensions: [("reason", reason)]).increment()
        }
    }

    /// ``vmEnteredError(reason:)`` or ``sandboxEnteredError(reason:)``. The
    /// other kinds have no error state to count.
    static func workloadEnteredError(_ kind: OperationResourceKind, reason: String) {
        switch kind {
        case .virtualMachine: vmEnteredError(reason: reason)
        case .sandbox: sandboxEnteredError(reason: reason)
        case .volume, .volumeSnapshot, .vmCheckpoint, .sandboxSnapshot: break
        }
    }

    /// A VM's observed state changed with no operation in flight (issue #260):
    /// agent reality moved out of band — a guest powered itself off, someone
    /// paused it over QMP, etc. The reconcile loop converges it back; this
    /// counter tracks how often drift happens at all.
    static func vmDriftDetected() {
        Counter(label: "strato_vm_drift_total").increment()
    }

    /// A single workload could not be projected into an agent's desired-state
    /// payload. Both dimensions are bounded enums owned by the assembler; no
    /// workload ids or exception messages enter metric labels.
    static func desiredStateAssemblyFailed(
        kind: String, reason: String, factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("kind", kind), ("reason", reason)]
        if let factory {
            Counter(
                label: "strato_desired_state_assembly_failures_total",
                dimensions: dimensions,
                factory: factory
            ).increment()
        } else {
            Counter(
                label: "strato_desired_state_assembly_failures_total",
                dimensions: dimensions
            ).increment()
        }
    }

    /// Workloads whose observed state has remained different from desired
    /// state past the steady-state grace window. Recorded for both bounded
    /// kinds on every sweep, including zero, so recovered series do not stick.
    static func recordDivergedWorkloads(kind: String, count: Int) {
        Gauge(label: "strato_diverged_workloads", dimensions: [("kind", kind)]).record(count)
    }

    // MARK: - Volume I/O limits (STR-270)

    /// One placed volume in an agent's complete observed-state snapshot.
    /// Values stay out of labels; the aggregate gauges below therefore remain
    /// bounded by agent count and the two fixed dimensions rather than volume
    /// cardinality.
    struct VolumeIOSample: Sendable {
        let configured: VolumeIOLimits?
        let applied: VolumeIOLimits?
        let observedRate: VolumeIOObservedRate?
    }

    /// Record the configured and read-back ceilings plus live traffic at the
    /// agent level. A full volume inventory drives this on every report,
    /// including zeroes, so removed limits and idle traffic do not leave stale
    /// series behind.
    static func recordVolumeIO(
        agentName: String,
        samples: [VolumeIOSample],
        factory: (any MetricsFactory)? = nil
    ) {
        recordVolumeIODimension(
            agentName: agentName,
            dimension: "iops",
            configured: samples.map { $0.configured.flatMap { $0.optionalIopsTotal } },
            applied: samples.map { $0.applied.flatMap { $0.optionalIopsTotal } },
            observed: samples.map { $0.observedRate?.iops },
            factory: factory)
        recordVolumeIODimension(
            agentName: agentName,
            dimension: "bytes_per_second",
            configured: samples.map { $0.configured.flatMap { $0.optionalBpsTotal } },
            applied: samples.map { $0.applied.flatMap { $0.optionalBpsTotal } },
            observed: samples.map { $0.observedRate?.bytesPerSecond },
            factory: factory)
    }

    private static func recordVolumeIODimension(
        agentName: String,
        dimension: String,
        configured: [Int64?],
        applied: [Int64?],
        observed: [Double?],
        factory: (any MetricsFactory)?
    ) {
        let dimensions = [("agent", agentName), ("dimension", dimension)]
        let configuredValues = configured.compactMap { $0 }
        let appliedValues = applied.compactMap { $0 }
        let observedValues = observed.compactMap { $0 }
        let atCeiling = zip(applied, observed).reduce(into: 0) { count, pair in
            guard let limit = pair.0, limit > 0, let rate = pair.1,
                rate >= Double(limit) * 0.9
            else { return }
            count += 1
        }

        recordGauge(
            label: "strato_volume_io_configured_limit_total",
            dimensions: dimensions,
            value: configuredValues.reduce(0) { $0 + Double($1) },
            factory: factory)
        recordGauge(
            label: "strato_volume_io_applied_limit_total",
            dimensions: dimensions,
            value: appliedValues.reduce(0) { $0 + Double($1) },
            factory: factory)
        recordGauge(
            label: "strato_volume_io_observed_rate_total",
            dimensions: dimensions,
            value: observedValues.reduce(0, +),
            factory: factory)
        recordGauge(
            label: "strato_volume_io_configured_volumes",
            dimensions: dimensions,
            value: Double(configuredValues.count),
            factory: factory)
        recordGauge(
            label: "strato_volume_io_applied_volumes",
            dimensions: dimensions,
            value: Double(appliedValues.count),
            factory: factory)
        recordGauge(
            label: "strato_volume_io_observed_at_ceiling_volumes",
            dimensions: dimensions,
            value: Double(atCeiling),
            factory: factory)
    }

    /// Stored secrets the configured primary/previous keyring cannot open.
    /// This is level-triggered and records zero at every startup so a repaired
    /// rotation clears the prior series. `table` is one of four fixed columns.
    static func recordUnopenableStoredSecrets(table: String, count: Int) {
        Gauge(
            label: "strato_secrets_encryption_unopenable",
            dimensions: [("table", table)]
        ).record(count)
    }

    // MARK: - Teardown safety (STR-98)

    /// A workload an agent holds was confirmed to have no control-plane row,
    /// so its teardown was authorized by tombstone. Expected to be near zero:
    /// ordinary deletes never come through here, because their rows survive
    /// until the agent confirms absence.
    static func workloadTombstoned(kind: String) {
        Counter(label: "strato_workload_tombstones_total", dimensions: [("kind", kind)]).increment()
    }

    /// An agent reported holding a workload that a sync omitted, and the row
    /// still exists — so teardown was refused. `reason` is
    /// `row_present_here` (the sync under-listed an agent's own workloads: an
    /// assembly or scoping bug) or `row_on_other_agent` (the node is running
    /// workloads still placed on a superseded agent record).
    ///
    /// This counter firing at all means the control plane described a host
    /// incorrectly. Alert on it: before STR-98 the same condition destroyed
    /// the workloads instead of counting them.
    static func workloadTeardownWithheld(reason: String) {
        Counter(label: "strato_workload_teardowns_withheld_total", dimensions: [("reason", reason)])
            .increment()
    }

    /// How many workloads an agent is currently holding that the control plane
    /// refused to authorize tearing down, by reason. Recorded on every report,
    /// including zero.
    ///
    /// The counter above only fires at the transition, so it answers "did this
    /// start happening" and nothing else: a control plane restarted while the
    /// condition persists emits nothing at all, and an operator who wasn't
    /// watching that minute has no signal. This is the level-triggered half —
    /// alert on it being above zero, not on the counter's rate.
    static func workloadClaimsHeld(
        agentName: String, reason: String, count: Int, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_workload_claims_held", dimensions: [("agent", agentName), ("reason", reason)],
            value: Double(count), factory: factory)
    }

    /// An agent refused a sync's teardowns because the blast-radius guard
    /// tripped.
    static func agentTeardownRefused() {
        Counter(label: "strato_agent_teardown_refusals_total").increment()
    }

    /// Whether an agent can currently enumerate its own workloads (STR-138).
    /// A gauge rather than a counter for the same reason as
    /// `workloadClaimsHeld`: a blind host is a standing condition — it
    /// advertises no capacity and converges nothing for as long as it lasts —
    /// so the alert is "above zero", not a rate.
    static func agentManifestUnreadable(
        agentName: String, unreadable: Bool, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_agent_manifest_unreadable", dimensions: [("agent", agentName)],
            value: unreadable ? 1 : 0, factory: factory)
    }

    /// Server-side refusal is distinct from the agent's own manifest warning.
    static func agentObservedInventoryRefused(
        agentName: String, refused: Bool, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_agent_observed_inventory_refused", dimensions: [("agent", agentName)],
            value: refused ? 1 : 0, factory: factory)
    }

    /// Forget the three gauges above for an agent that stopped reporting here.
    /// It may be with another replica, whose newer answer an old one would hide.
    static func removeAgentInventoryHealth(agentName: String, factory: (any MetricsFactory)? = nil) {
        let agent = [("agent", agentName)]
        destroyGauge(label: "strato_agent_manifest_unreadable", dimensions: agent, factory: factory)
        destroyGauge(label: "strato_agent_observed_inventory_refused", dimensions: agent, factory: factory)
        for reason in [AgentWorkloadClaim.heldRowPresentReason, AgentWorkloadClaim.heldOtherAgentBucket] {
            destroyGauge(
                label: "strato_workload_claims_held", dimensions: agent + [("reason", reason)], factory: factory)
        }
    }

    /// Rejected LB facts, without resource or agent IDs as metric labels.
    /// The companion debug log identifies the reporter without unbounded
    /// timeseries cardinality.
    static func recordUnauthorizedLoadBalancerObservation() {
        Counter(label: "strato_load_balancer_unauthorized_observations_total").increment()
    }

    // MARK: - HTTP request layer

    /// RED metrics for the whole API surface, emitted once per request by
    /// `MetricsMiddleware`. `route` is the matched route pattern (e.g.
    /// `/api/vms/:vmID`) rather than the concrete path, so cardinality stays
    /// bounded no matter how many resources exist; unmatched requests fall back
    /// to `unmatched`. `status` is bucketed by class (`2xx`, `4xx`, ...) for the
    /// counter to keep label cardinality low, while the duration timer carries
    /// only method + route.
    /// Label of the RED duration histogram. Named here because the histogram's
    /// bucket bounds are configured by label at OTel bootstrap
    /// (`ObservabilityBootstrap`) — sharing the constant keeps the override
    /// pinned to the instrument it widens.
    static let httpRequestDurationMetric = "strato_http_server_request_duration_seconds"

    static func recordHTTPRequest(method: String, route: String, statusClass: String, durationSeconds: Double) {
        Counter(
            label: "strato_http_server_requests_total",
            dimensions: [("method", method), ("route", route), ("status", statusClass)]
        ).increment()
        Timer(
            label: Telemetry.httpRequestDurationMetric,
            dimensions: [("method", method), ("route", route)]
        ).recordSeconds(durationSeconds)
    }

    // MARK: - Scheduler / placement

    /// A placement decision resolved. `outcome` is `success` (an agent was
    /// selected), `no_candidate` (constraints/resources left no eligible
    /// agent), or `error` (an unexpected failure). `strategy` records which
    /// selection policy ran. The companion timer captures selection latency.
    static func recordPlacement(strategy: String, outcome: String, durationSeconds: Double) {
        Counter(
            label: "strato_scheduler_placements_total",
            dimensions: [("strategy", strategy), ("outcome", outcome)]
        ).increment()
        Timer(
            label: "strato_scheduler_placement_duration_seconds",
            dimensions: [("strategy", strategy)]
        ).recordSeconds(durationSeconds)
    }

    /// How a workload got its host, from the first read to the committed
    /// placement, with every retry. `outcome` is `placed`, `failed`, or
    /// `skipped` when there was nothing left to place.
    static func recordHostPlacement(workload: String, outcome: String, duration: Duration) {
        Timer(
            label: "strato_placement_duration_seconds",
            dimensions: [("workload", workload), ("outcome", outcome)]
        ).recordSeconds(duration.asSeconds)
    }

    /// Hosts that a placement loaded. `search` is `short_list`, or `all_hosts`
    /// when the strategy needs every host or none on the list would do.
    static func recordPlacementHostsRead(_ count: Int, search: String, duration: Duration) {
        Counter(label: "strato_placement_hosts_read_total", dimensions: [("search", search)])
            .increment(by: Int64(count))
        Timer(label: "strato_placement_host_read_duration_seconds", dimensions: [("search", search)])
            .recordSeconds(duration.asSeconds)
    }

    /// Hosts whose reservations a placement read, one Valkey script call each.
    static func recordPlacementReservationsRead(_ count: Int) {
        Counter(label: "strato_placement_reservations_read_total").increment(by: Int64(count))
    }

    /// A placement started over. `reason` is `reservation_lost`, or
    /// `inputs_changed` when the workload or the host changed meanwhile.
    static func recordPlacementRetry(reason: String) {
        Counter(label: "strato_placement_retries_total", dimensions: [("reason", reason)]).increment()
    }

    // MARK: - Authorization (Cedar)

    /// A Cedar authorization decision was evaluated. `decision` is `allow` or
    /// `deny`; the timer records evaluation latency (entity-slice load plus
    /// policy-set evaluation). Every `IAMAuthorizer.authorize` funnels here, so
    /// this is the allow/deny rate for the entire API.
    static func recordAuthzDecision(allowed: Bool, durationSeconds: Double) {
        Counter(
            label: "strato_authz_decisions_total",
            dimensions: [("decision", allowed ? "allow" : "deny")]
        ).increment()
        Timer(label: "strato_authz_evaluation_duration_seconds").recordSeconds(durationSeconds)
    }

    // MARK: - IPAM

    /// A NIC address was allocated from a logical network's subnet. `family` is
    /// `ipv4` or `ipv6`.
    static func ipamAllocated(family: String) {
        Counter(label: "strato_ipam_allocations_total", dimensions: [("family", family)]).increment()
    }

    /// An address allocation failed. `reason` distinguishes `pool_exhausted`
    /// (no free host addresses) from configuration faults (`invalid_subnet`,
    /// `invalid_gateway`). `pool_exhausted` in particular is the alertable
    /// capacity signal.
    static func ipamAllocationFailed(family: String, reason: String) {
        Counter(
            label: "strato_ipam_allocation_failures_total",
            dimensions: [("family", family), ("reason", reason)]
        ).increment()
    }

    /// Number of canonical MAC addresses currently assigned to more than one
    /// VM or sandbox interface. Recorded by the startup audit; zero is healthy.
    static func recordDuplicateMACAddressGroups(_ count: Int) {
        Gauge(label: "strato_network_interface_duplicate_mac_addresses").record(Double(count))
    }

    // MARK: - Desired-state polling

    /// A desired-state long-poll resolved (STR-146). Both dimensions are typed
    /// finite sets; no ETag, agent identity, or response detail can create an
    /// unbounded counter series.
    ///
    /// The ratio is the health signal for the pull transport: a fleet that is
    /// converged should sit almost entirely on `not_modified`, so a sustained
    /// `served` rate with no mutation traffic means the digest is churning —
    /// some per-assembly value escaped `DesiredStateDigest.volatilePaths` and
    /// every agent is refetching its full state on every poll.
    static func recordDesiredStatePoll(mode: DesiredStatePollMode, outcome: DesiredStatePollOutcome) {
        Counter(
            label: "strato_agent_poll_total",
            dimensions: [("mode", mode.rawValue), ("outcome", outcome.rawValue)]
        ).increment()
    }

    /// Unix timestamp of the last full payload served to an agent in response
    /// to a request without `If-None-Match`. Conditional `200`s deliberately
    /// do not update it: they prove the latency path works, not the periodic
    /// correctness backstop. Called only after the full response is encoded.
    static func recordDesiredStateFullRefetch(agentName: String, at date: Date = Date()) {
        Gauge(
            label: "strato_agent_desired_state_last_full_refetch_timestamp_seconds",
            dimensions: [("agent", agentName)]
        ).record(date.timeIntervalSince1970)
    }

    // MARK: - Resource pressure and contention (STR-266)

    /// Publish a host snapshot as remote gauges. Kernel counters are gauges
    /// here because monotonicity belongs to the agent/host and may reset when
    /// either restarts. `agent_id` is a control-plane-issued UUID; signal,
    /// resource, stall, and event are closed vocabularies.
    static func recordHostMemoryAccounting(
        agentID: String, accounting: HostMemoryAccounting, factory: (any MetricsFactory)? = nil
    ) {
        for (operand, bytes) in [
            ("physical", accounting.physicalBytes),
            ("host_reserved", accounting.hostReservedBytes), ("workload_effective", accounting.workloadEffectiveBytes),
            ("remaining_allocatable", accounting.remainingAllocatableBytes),
        ] {
            recordGauge(
                label: "strato_agent_memory_\(operand)_bytes", dimensions: [("agent_id", agentID)],
                value: Double(bytes), factory: factory)
        }
    }

    static func recordHostResourceTelemetry(
        agentID: String,
        telemetry: HostResourceTelemetry,
        factory: (any MetricsFactory)? = nil
    ) {
        let base = [("agent_id", agentID)]
        recordGauge(
            label: "strato_agent_resource_health",
            dimensions: base,
            value: telemetry.health.metricValue,
            factory: factory)
        recordPressure(
            prefix: "strato_agent", base: base, resource: "cpu",
            pressure: telemetry.cpuPressure, factory: factory)
        recordPressure(
            prefix: "strato_agent", base: base, resource: "memory",
            pressure: telemetry.memoryPressure, factory: factory)
        recordPressure(
            prefix: "strato_agent", base: base, resource: "io",
            pressure: telemetry.ioPressure, factory: factory)

        for (signal, label, value) in [
            ("swap_total_bytes", "strato_agent_swap_total_bytes", telemetry.swapTotalBytes),
            ("swap_used_bytes", "strato_agent_swap_used_bytes", telemetry.swapUsedBytes),
            ("zswap_stored_bytes", "strato_agent_zswap_stored_bytes", telemetry.zswapStoredBytes),
            ("zswap_pool_bytes", "strato_agent_zswap_pool_bytes", telemetry.zswapPoolBytes),
            ("zram_used_bytes", "strato_agent_zram_used_bytes", telemetry.zramUsedBytes),
            ("major_faults_total", "strato_agent_major_faults_total", telemetry.majorFaultsTotal),
            (
                "reclaim_scanned_pages_total", "strato_agent_reclaim_scanned_pages_total",
                telemetry.reclaimScannedPagesTotal
            ),
            (
                "reclaim_reclaimed_pages_total", "strato_agent_reclaim_reclaimed_pages_total",
                telemetry.reclaimReclaimedPagesTotal
            ),
            ("oom_kills_total", "strato_agent_oom_kills_total", telemetry.oomKillsTotal),
        ] {
            recordRemoteValue(
                prefix: "strato_agent", base: base, signal: signal,
                label: label, value: value, factory: factory)
        }
        for (signal, label, value) in [
            (
                "swap_in_pages_total", "strato_agent_swap_in_pages_total",
                telemetry.optionalSwapInPagesTotal
            ),
            (
                "swap_out_pages_total", "strato_agent_swap_out_pages_total",
                telemetry.optionalSwapOutPagesTotal
            ),
            (
                "zram_original_bytes", "strato_agent_zram_original_bytes",
                telemetry.optionalZramOriginalBytes
            ),
        ] {
            recordRemoteValue(
                prefix: "strato_agent", base: base, signal: signal,
                label: label, value: value ?? .unavailable, factory: factory)
        }
        for (signal, label, value) in [
            (
                "swap_in_pages_per_second", "strato_agent_swap_in_pages_per_second",
                telemetry.optionalSwapInPagesPerSecond
            ),
            (
                "swap_out_pages_per_second", "strato_agent_swap_out_pages_per_second",
                telemetry.optionalSwapOutPagesPerSecond
            ),
        ] {
            recordGauge(
                label: "strato_agent_resource_signal_available", dimensions: base + [("signal", signal)],
                value: value == nil ? 0 : 1, factory: factory)
            if let value { recordGauge(label: label, dimensions: base, value: value, factory: factory) }
        }
        for (tier, original, compressed) in [
            (
                "zswap", telemetry.zswapStoredBytes.optionalValue,
                telemetry.zswapPoolBytes.optionalValue
            ),
            (
                "zram",
                (telemetry.hasZramOriginalBytes && telemetry.zramOriginalBytes.hasValue
                    ? telemetry.zramOriginalBytes.value : nil),
                telemetry.zramUsedBytes.optionalValue
            ),
        ] {
            if let original, let compressed, compressed > 0 {
                recordGauge(
                    label: "strato_agent_memory_compression_ratio",
                    dimensions: base + [("tier", tier)], value: Double(original) / Double(compressed), factory: factory)
            }
        }
        for warning in ["swap_thrashing", "oom_kill"] {
            recordGauge(
                label: "strato_agent_memory_warning", dimensions: base + [("warning", warning)],
                value: telemetry.hasMemoryWarnings && telemetry.memoryWarnings.values.contains(warning) ? 1 : 0,
                factory: factory)
        }
        recordGauge(
            label: "strato_agent_memory_profile_enabled", dimensions: base,
            value: telemetry.hasMemoryProfile ? 1 : 0, factory: factory)
        for tier in HostMemoryProfileConfiguration.Tier.knownCases {
            let dimensions = base + [("tier", tier.protocolValue)]
            recordGauge(
                label: "strato_agent_memory_profile_configured_tier", dimensions: dimensions,
                value: telemetry.hasMemoryProfile && telemetry.memoryProfile.hasConfigured
                    && telemetry.memoryProfile.configured.tier == tier ? 1 : 0, factory: factory)
            recordGauge(
                label: "strato_agent_memory_profile_effective_tier", dimensions: dimensions,
                value: telemetry.hasMemoryProfile && telemetry.memoryProfile.hasEffectiveTier
                    && telemetry.memoryProfile.effectiveTier == tier ? 1 : 0, factory: factory)
        }
        if telemetry.hasMemoryProfile {
            let profile = telemetry.memoryProfile
            recordGauge(
                label: "strato_agent_memory_profile_healthy", dimensions: base,
                value: profile.hasReason ? 0 : 1, factory: factory)
        }
        let mglru = telemetry.mglruEnabled
        recordRemoteValue(
            prefix: "strato_agent", base: base, signal: "mglru_enabled",
            label: "strato_agent_mglru_enabled",
            value: ResourceTelemetryValue(
                availability: mglru.availability,
                value: mglru.hasValue ? (mglru.value ? 1 : 0) : nil),
            factory: factory)
    }

    /// Publish one workload snapshot and the existing QEMU balloon values.
    /// Only server-issued agent/workload UUIDs and bounded enums become labels;
    /// names, projects, tenants, tags, errors, and cgroup paths never do.
    static func recordWorkloadResourceTelemetry(
        agentID: String,
        workloadID: String,
        kind: WorkloadKind,
        telemetry: WorkloadResourceTelemetry?,
        balloon: VMMemoryStats? = nil,
        factory: (any MetricsFactory)? = nil
    ) {
        let base = [
            ("agent_id", agentID),
            ("workload_id", workloadID),
            ("kind", kind.protocolValue),
        ]

        if let telemetry {
            recordGauge(
                label: "strato_workload_resource_health", dimensions: base,
                value: telemetry.health.metricValue, factory: factory)
            recordAvailability(
                prefix: "strato_workload", base: base, signal: "cgroup_v2",
                available: telemetry.cgroupV2 == .available, factory: factory)
            recordPressure(
                prefix: "strato_workload", base: base, resource: "cpu",
                pressure: telemetry.cpuPressure, factory: factory)
            recordPressure(
                prefix: "strato_workload", base: base, resource: "memory",
                pressure: telemetry.memoryPressure, factory: factory)
            recordPressure(
                prefix: "strato_workload", base: base, resource: "io",
                pressure: telemetry.ioPressure, factory: factory)

            for (signal, label, value, scale) in [
                (
                    "memory_current_bytes", "strato_workload_memory_current_bytes",
                    telemetry.memoryCurrentBytes, 1.0
                ),
                (
                    "cpu_usage_microseconds_total", "strato_workload_cpu_usage_seconds_total",
                    telemetry.cpuUsageMicroseconds, 0.000_001
                ),
                (
                    "cpu_throttled_microseconds_total", "strato_workload_cpu_throttled_seconds_total",
                    telemetry.cpuThrottledMicroseconds, 0.000_001
                ),
                (
                    "cpu_throttled_periods_total", "strato_workload_cpu_throttled_periods_total",
                    telemetry.cpuThrottledPeriodsTotal, 1.0
                ),
                (
                    "guest_steal_microseconds_total", "strato_workload_guest_steal_seconds_total",
                    telemetry.guestStealMicroseconds, 0.000_001
                ),
            ] {
                recordRemoteValue(
                    prefix: "strato_workload", base: base, signal: signal,
                    label: label, value: value, scale: scale, factory: factory)
            }

            let events = telemetry.memoryEvents
            for (event, value) in [
                ("low", events.low), ("high", events.high), ("max", events.max),
                ("oom", events.oom), ("oom_kill", events.oomKill),
                ("oom_group_kill", events.oomGroupKill),
            ] {
                let signal = "memory_events_\(event)"
                recordRemoteValue(
                    prefix: "strato_workload", base: base, signal: signal,
                    label: "strato_workload_memory_events_total",
                    value: ResourceTelemetryValue(
                        availability: events.availability,
                        value: value),
                    extraDimensions: [("event", event)],
                    factory: factory)
            }
        } else {
            destroyGauge(
                label: "strato_workload_resource_health",
                dimensions: base, factory: factory)
            recordAvailability(
                prefix: "strato_workload", base: base, signal: "cgroup_v2",
                available: false, factory: factory)
            for resource in ["cpu", "memory", "io"] {
                recordPressure(
                    prefix: "strato_workload", base: base, resource: resource,
                    pressure: .unavailable, factory: factory)
            }
            for (signal, label) in [
                ("memory_current_bytes", "strato_workload_memory_current_bytes"),
                ("cpu_usage_microseconds_total", "strato_workload_cpu_usage_seconds_total"),
                (
                    "cpu_throttled_microseconds_total",
                    "strato_workload_cpu_throttled_seconds_total"
                ),
                (
                    "cpu_throttled_periods_total",
                    "strato_workload_cpu_throttled_periods_total"
                ),
                (
                    "guest_steal_microseconds_total",
                    "strato_workload_guest_steal_seconds_total"
                ),
            ] {
                recordRemoteValue(
                    prefix: "strato_workload", base: base, signal: signal,
                    label: label, value: .unavailable, factory: factory)
            }
            for event in ["low", "high", "max", "oom", "oom_kill", "oom_group_kill"] {
                recordRemoteValue(
                    prefix: "strato_workload", base: base,
                    signal: "memory_events_\(event)",
                    label: "strato_workload_memory_events_total",
                    value: .unavailable,
                    extraDimensions: [("event", event)],
                    factory: factory)
            }
        }

        for (signal, label, value) in [
            (
                "balloon_total_bytes", "strato_workload_balloon_total_bytes",
                balloon.map { ResourceTelemetryValue.available($0.totalBytes) } ?? .unavailable
            ),
            (
                "balloon_available_bytes", "strato_workload_balloon_available_bytes",
                balloon.map { ResourceTelemetryValue.available($0.availableBytes) } ?? .unavailable
            ),
            (
                "balloon_actual_bytes", "strato_workload_balloon_actual_bytes",
                balloon.flatMap { $0.optionalBalloonActualBytes }.map(
                    ResourceTelemetryValue.available)
                    ?? .unavailable
            ),
        ] {
            recordRemoteValue(
                prefix: "strato_workload", base: base, signal: signal,
                label: label, value: value, factory: factory)
        }
    }

    /// Remove every series belonging to a finalized workload. UUID identity is
    /// required for attribution while a workload exists, but finalized UUIDs
    /// must not accumulate forever in a long-lived collector process.
    static func removeWorkloadResourceTelemetry(
        agentID: String,
        workloadID: String,
        kind: WorkloadKind,
        factory: (any MetricsFactory)? = nil
    ) {
        let base = [
            ("agent_id", agentID),
            ("workload_id", workloadID),
            ("kind", kind.protocolValue),
        ]
        recordWorkloadResourceTelemetry(
            agentID: agentID, workloadID: workloadID, kind: kind,
            telemetry: nil, balloon: nil, factory: factory)

        let availabilitySignals = [
            "cgroup_v2",
            "psi_cpu_some", "psi_cpu_full",
            "psi_memory_some", "psi_memory_full",
            "psi_io_some", "psi_io_full",
            "memory_current_bytes",
            "cpu_usage_microseconds_total",
            "cpu_throttled_microseconds_total",
            "cpu_throttled_periods_total",
            "guest_steal_microseconds_total",
            "memory_events_low", "memory_events_high", "memory_events_max",
            "memory_events_oom", "memory_events_oom_kill", "memory_events_oom_group_kill",
            "balloon_total_bytes", "balloon_available_bytes", "balloon_actual_bytes",
        ]
        for signal in availabilitySignals {
            destroyGauge(
                label: "strato_workload_resource_signal_available",
                dimensions: base + [("signal", signal)],
                factory: factory)
        }
    }

    private static func recordPressure(
        prefix: String,
        base: [(String, String)],
        resource: String,
        pressure: PressureStallTelemetry,
        factory: (any MetricsFactory)?
    ) {
        for (stall, sample) in [
            ("some", pressure.optionalSome), ("full", pressure.optionalFull),
        ] {
            let dimensions = base + [("resource", resource), ("stall", stall)]
            let available = pressure.availability == .available && sample != nil
            recordAvailability(
                prefix: prefix, base: base,
                signal: "psi_\(resource)_\(stall)", available: available,
                factory: factory)
            guard let sample, available else {
                destroyGauge(
                    label: "\(prefix)_pressure_average10_percent",
                    dimensions: dimensions, factory: factory)
                destroyGauge(
                    label: "\(prefix)_pressure_total_seconds",
                    dimensions: dimensions, factory: factory)
                continue
            }
            recordGauge(
                label: "\(prefix)_pressure_average10_percent",
                dimensions: dimensions, value: sample.average10, factory: factory)
            recordGauge(
                label: "\(prefix)_pressure_total_seconds",
                dimensions: dimensions,
                value: Double(sample.totalMicroseconds) / 1_000_000,
                factory: factory)
        }
    }

    private static func recordRemoteValue(
        prefix: String,
        base: [(String, String)],
        signal: String,
        label: String,
        value: ResourceTelemetryValue,
        extraDimensions: [(String, String)] = [],
        scale: Double = 1,
        factory: (any MetricsFactory)?
    ) {
        let available = value.availability == .available && value.hasValue
        recordAvailability(
            prefix: prefix, base: base, signal: signal,
            available: available, factory: factory)
        let dimensions = base + extraDimensions
        guard available else {
            destroyGauge(label: label, dimensions: dimensions, factory: factory)
            return
        }
        recordGauge(
            label: label, dimensions: dimensions,
            value: Double(value.value) * scale, factory: factory)
    }

    private static func recordAvailability(
        prefix: String,
        base: [(String, String)],
        signal: String,
        available: Bool,
        factory: (any MetricsFactory)?
    ) {
        recordGauge(
            label: "\(prefix)_resource_signal_available",
            dimensions: base + [("signal", signal)],
            value: available ? 1 : 0,
            factory: factory)
    }

    private static func destroyGauge(
        label: String,
        dimensions: [(String, String)],
        factory: (any MetricsFactory)?
    ) {
        let gauge =
            if let factory {
                Gauge(label: label, dimensions: dimensions, factory: factory)
            } else {
                Gauge(label: label, dimensions: dimensions)
            }
        gauge.destroy()
    }

    static func recordGuestIdentityMint(outcome: String) {
        Counter(
            label: "strato_guest_identity_mints_total",
            dimensions: [("outcome", outcome)]
        ).increment()
    }

    /// An agent's request for a guest's certificate was answered. `outcome` is
    /// `issued` or a `GuestIdentityRefusal`.
    static func recordGuestCertificate(
        kind: String, outcome: String, elapsed: Duration, factory: (any MetricsFactory)? = nil
    ) {
        let dimensions = [("guest", kind), ("outcome", outcome)]
        incrementCounter(label: "strato_guest_certificates_total", dimensions: dimensions, count: 1, factory: factory)
        recordTimer(
            label: "strato_guest_certificate_duration_seconds", dimensions: dimensions, elapsed: elapsed,
            factory: factory)
    }

    enum GuestSignerOperation: String, Sendable {
        /// Find or create an organization's signer, when certificates are turned on.
        case prepare
        case sign
    }

    /// The key service was asked for one organization. Labelled by organization
    /// so that one signer that fails can be told from a key service that is
    /// down. The latency isn't: it says something about the key service alone.
    static func recordGuestSignerRequest(
        _ operation: GuestSignerOperation, organizationID: UUID, result: GuestSignerResult, elapsed: Duration,
        factory: (any MetricsFactory)? = nil
    ) {
        incrementCounter(
            label: "strato_guest_signer_requests_total",
            dimensions: [
                ("organization_id", organizationID.uuidString.lowercased()), ("operation", operation.rawValue),
                ("result", result.rawValue),
            ], count: 1, factory: factory)
        recordTimer(
            label: "strato_guest_signer_request_duration_seconds",
            dimensions: [("operation", operation.rawValue), ("result", result.rawValue)], elapsed: elapsed,
            factory: factory)
    }

    /// The revision of the roots that an organization's guests are given. It
    /// rises when the key service had to make a new signer.
    static func recordGuestTrustBundle(
        organizationID: UUID, sequence: Int64, factory: (any MetricsFactory)? = nil
    ) {
        recordGauge(
            label: "strato_guest_trust_bundle_sequence",
            dimensions: [("organization_id", organizationID.uuidString.lowercased())], value: Double(sequence),
            factory: factory)
    }

    static func removeGuestTrustBundle(organizationID: UUID, factory: (any MetricsFactory)? = nil) {
        destroyGauge(
            label: "strato_guest_trust_bundle_sequence",
            dimensions: [("organization_id", organizationID.uuidString.lowercased())], factory: factory)
    }

    /// What an agent reports about the certificates of its guests (STR-175).
    ///
    /// By host and kind of guest, never by guest: the agent's log names those.
    /// Counters are reported as gauges because the agent owns their
    /// monotonicity and starts them over when it restarts.
    ///
    /// A report replaces the one before it. What it leaves out is forgotten: an
    /// agent that restarted without such guests says nothing about them, and its
    /// new connection can take over from the old one without a disconnect.
    static func recordGuestIdentityHealth(
        agentID: String, health: GuestIdentityHealth?, factory: (any MetricsFactory)? = nil
    ) {
        for (guest, health) in [("vm", health?.optionalVms), ("sandbox", health?.optionalSandboxes)] {
            guard let health else {
                removeGuestIdentityHealth(agentID: agentID, guest: guest, factory: factory)
                continue
            }
            for signal in guestIdentitySignals(agentID: agentID, guest: guest, health) {
                recordGauge(
                    label: signal.label, dimensions: signal.dimensions, value: signal.value, factory: factory)
            }
        }
    }

    /// Forget a host whose reports stopped. Its last numbers would otherwise
    /// stand for good, also after it reconnected to another replica.
    static func removeGuestIdentityHealth(agentID: String, factory: (any MetricsFactory)? = nil) {
        for guest in ["vm", "sandbox"] {
            removeGuestIdentityHealth(agentID: agentID, guest: guest, factory: factory)
        }
    }

    private static func removeGuestIdentityHealth(agentID: String, guest: String, factory: (any MetricsFactory)?) {
        for signal in guestIdentitySignals(agentID: agentID, guest: guest, GuestIdentityKindHealth()) {
            destroyGauge(label: signal.label, dimensions: signal.dimensions, factory: factory)
        }
    }

    private static func guestIdentitySignals(
        agentID: String, guest: String, _ health: GuestIdentityKindHealth
    ) -> [(label: String, dimensions: [(String, String)], value: Double)] {
        let base = [("agent_id", agentID), ("guest", guest)]
        var signals: [(label: String, dimensions: [(String, String)], value: Double)] = [
            ("strato_agent_guest_certificates_failing", base, Double(health.failing)),
            ("strato_agent_guest_certificate_longest_failure_seconds", base, health.longestFailureSeconds),
            ("strato_agent_guest_trust_bundle_age_seconds", base, health.oldestBundleAgeSeconds),
            ("strato_agent_guest_trust_bundles_outdated", base, Double(health.outdatedBundles)),
            ("strato_agent_guest_identity_streams", base, Double(health.openStreams)),
            ("strato_agent_guest_identity_undelivered_total", base, Double(health.undelivered)),
        ]
        for (state, count) in [
            ("ready", health.ready), ("expiring", health.expiring), ("issuing", health.issuing),
            ("refused", health.refused),
        ] {
            signals.append(("strato_agent_guest_identities", base + [("state", state)], Double(count)))
        }
        for (state, count) in [
            ("connected", health.channelsConnected), ("incompatible", health.channelsIncompatible),
            ("missing", health.channelsMissing),
        ] {
            signals.append(("strato_agent_guest_identity_channels", base + [("state", state)], Double(count)))
        }
        for (operation, requests) in [("issue", health.issues), ("renew", health.renewals)] {
            let base = base + [("operation", operation)]
            for (outcome, count) in [
                ("issued", requests.issued), ("refused", requests.refused), ("unavailable", requests.unavailable),
                ("unreachable", requests.unreachable), ("rejected", requests.rejected),
            ] {
                signals.append(
                    (
                        "strato_agent_guest_certificate_requests_total", base + [("outcome", outcome)],
                        Double(count)
                    ))
            }
            signals.append(("strato_agent_guest_certificate_request_seconds_total", base, requests.seconds))
        }
        return signals
    }

    /// When the DNS zone exporter last confirmed that its files match the
    /// control plane. Changed or not: a stale value means it cannot reach it.
    static func recordDNSExportSuccess(at date: Date = Date(), factory: (any MetricsFactory)? = nil) {
        recordGauge(
            label: "strato_dns_export_last_success_timestamp_seconds", value: date.timeIntervalSince1970,
            factory: factory)
    }

    /// How many zones clients outside may resolve, and so depend on the exporter.
    static func recordInboundDNSZones(count: Int, factory: (any MetricsFactory)? = nil) {
        recordGauge(label: "strato_dns_inbound_zones", value: Double(count), factory: factory)
    }

    // MARK: - Metric construction

    private static func recordGauge(
        label: String,
        dimensions: [(String, String)] = [],
        value: Double,
        factory: (any MetricsFactory)?
    ) {
        let gauge =
            if let factory {
                Gauge(label: label, dimensions: dimensions, factory: factory)
            } else {
                Gauge(label: label, dimensions: dimensions)
            }
        gauge.record(value)
    }

    private static func recordTimer(
        label: String,
        dimensions: [(String, String)] = [],
        elapsed: Duration,
        factory: (any MetricsFactory)?
    ) {
        let timer =
            if let factory {
                Timer(label: label, dimensions: dimensions, factory: factory)
            } else {
                Timer(label: label, dimensions: dimensions)
            }
        timer.recordSeconds(elapsed.asSeconds)
    }

    private static func incrementCounter(
        label: String,
        dimensions: [(String, String)] = [],
        count: Int,
        factory: (any MetricsFactory)?
    ) {
        guard count > 0 else { return }
        let counter =
            if let factory {
                Counter(label: label, dimensions: dimensions, factory: factory)
            } else {
                Counter(label: label, dimensions: dimensions)
            }
        counter.increment(by: Int64(count))
    }
}

private extension ResourcePressureHealth {
    var metricValue: Double {
        switch self {
        case .unknown, .unspecified, .UNRECOGNIZED: 0
        case .healthy: 1
        case .pressured: 2
        case .critical: 3
        }
    }
}
