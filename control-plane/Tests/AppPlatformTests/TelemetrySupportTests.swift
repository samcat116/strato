import Foundation
import MetricsTestKit
import StratoShared
import Testing

@testable import App

@Suite("Telemetry support")
struct TelemetrySupportTests {

    @Test("a host's guest identity report becomes gauges by kind, and goes when the host does")
    func guestIdentityHealthMetrics() throws {
        let metrics = TestMetrics()
        var renewals = GuestCertificateRequestCounts.none
        renewals.issued = 7
        renewals.seconds = 1.5
        var vms = GuestIdentityKindHealth(renewals: renewals, openStreams: 4)
        vms.ready = 3
        vms.channelsMissing = 1
        Telemetry.recordGuestIdentityHealth(agentID: "a", health: GuestIdentityHealth(vms: vms), factory: metrics)

        let base = [("agent_id", "a"), ("guest", "vm")]
        func gauge(_ label: String, _ more: [(String, String)] = []) throws -> Double? {
            try metrics.expectGauge(label, base + more).lastValue
        }
        #expect(try gauge("strato_agent_guest_identities", [("state", "ready")]) == 3)
        #expect(try gauge("strato_agent_guest_identity_channels", [("state", "missing")]) == 1)
        #expect(try gauge("strato_agent_guest_identity_streams") == 4)
        #expect(
            try gauge(
                "strato_agent_guest_certificate_requests_total", [("operation", "renew"), ("outcome", "issued")]) == 7)
        #expect(
            try gauge("strato_agent_guest_certificate_request_seconds_total", [("operation", "renew")]) == 1.5)
        // Nothing for a kind of guest that the host has none of.
        #expect(metrics.recorders.allSatisfy { !$0.dimensions.contains { $0.1 == "sandbox" } })

        Telemetry.removeGuestIdentityHealth(agentID: "a", factory: metrics)
        #expect(metrics.recorders.isEmpty)
    }

    @Test("a report without a kind of guest takes the last one's numbers away")
    func guestIdentityHealthOmission() throws {
        let metrics = TestMetrics()
        let kind = GuestIdentityKindHealth(renewals: .none, openStreams: 1)
        func reported() -> Set<String> {
            Set(metrics.recorders.compactMap { $0.dimensions.first { $0.0 == "guest" }?.1 })
        }
        Telemetry.recordGuestIdentityHealth(
            agentID: "a", health: GuestIdentityHealth(vms: kind, sandboxes: kind), factory: metrics)
        #expect(reported() == ["vm", "sandbox"])
        Telemetry.recordGuestIdentityHealth(agentID: "a", health: GuestIdentityHealth(vms: kind), factory: metrics)
        #expect(reported() == ["vm"])
        Telemetry.recordGuestIdentityHealth(agentID: "a", health: nil, factory: metrics)
        #expect(reported().isEmpty)
    }

    @Test("guest signer metrics name the organization but no guest")
    func guestSignerMetrics() throws {
        let metrics = TestMetrics()
        let organizationID = UUID()
        let organization = ("organization_id", organizationID.uuidString.lowercased())
        Telemetry.recordGuestSignerRequest(
            .sign, organizationID: organizationID, result: .unreachable, elapsed: .seconds(2), factory: metrics)
        let requests = try metrics.expectCounter(
            "strato_guest_signer_requests_total",
            [organization, ("operation", "sign"), ("result", "key_service_unreachable")])
        #expect(requests.values == [1])
        let latency = try metrics.expectTimer(
            "strato_guest_signer_request_duration_seconds",
            [("operation", "sign"), ("result", "key_service_unreachable")])
        #expect(latency.values == [2_000_000_000])

        Telemetry.recordGuestTrustBundle(organizationID: organizationID, sequence: 3, factory: metrics)
        #expect(try metrics.expectGauge("strato_guest_trust_bundle_sequence", [organization]).lastValue == 3)
        Telemetry.removeGuestTrustBundle(organizationID: organizationID, factory: metrics)
        #expect(throws: (any Error).self) {
            try metrics.expectGauge("strato_guest_trust_bundle_sequence", [organization])
        }
    }

    @Test("workload log pressure metrics count losses and clear queue gauges")
    func workloadLogMetrics() throws {
        let metrics = TestMetrics()
        Telemetry.recordWorkloadLogQueue(kind: "sandbox", count: 4, bytes: 1024, factory: metrics)
        let depth = try metrics.expectGauge("strato_workload_log_queue_depth", [("kind", "sandbox")])
        let bytes = try metrics.expectGauge("strato_workload_log_queue_bytes", [("kind", "sandbox")])
        #expect(depth.lastValue == 4)
        #expect(bytes.lastValue == 1024)
        Telemetry.recordWorkloadLogQueue(kind: "sandbox", count: 0, bytes: 0, factory: metrics)
        #expect(depth.lastValue == 0)
        #expect(bytes.lastValue == 0)
        Telemetry.workloadLogsDropped(kind: "sandbox", reason: "overflow", count: 7, factory: metrics)
        #expect(
            try metrics.expectCounter(
                "strato_workload_log_dropped_total", [("kind", "sandbox"), ("reason", "overflow")]
            ).totalValue == 7)
        Telemetry.workloadLogPushFailed(kind: "sandbox", factory: metrics)
        #expect(
            try metrics.expectCounter("strato_workload_log_push_failures_total", [("kind", "sandbox")]).totalValue == 1)
        Telemetry.workloadLogBatchCompleted(kind: "sandbox", elapsed: .milliseconds(25), factory: metrics)
        #expect(
            try metrics.expectTimer("strato_workload_log_batch_duration_seconds", [("kind", "sandbox")]).values.count
                == 1)
    }

    @Test("Coordination gauge clears on recovery and degraded operations are counted")
    func coordinationDegradationMetrics() throws {
        let metrics = TestMetrics()
        Telemetry.coordinationStoreUnavailable(true, factory: metrics)
        let gauge = try metrics.expectGauge("strato_coordination_store_unavailable", [])
        #expect(gauge.lastValue == 1)
        Telemetry.coordinationStoreUnavailable(false, factory: metrics)
        #expect(gauge.lastValue == 0)
        Telemetry.coordinationFailOpen(operation: "rateLimit.hit", factory: metrics)
        let counter = try metrics.expectCounter("strato_coordination_fail_open_total", [("operation", "rateLimit.hit")])
        #expect(counter.totalValue == 1)
    }

    @Test("inventory refusal gauge distinguishes server refusal and clears on recovery")
    func inventoryRefusalGauge() throws {
        let metrics = TestMetrics()
        Telemetry.agentObservedInventoryRefused(agentName: "guard-agent", refused: true, factory: metrics)
        let gauge = try metrics.expectGauge("strato_agent_observed_inventory_refused", [("agent", "guard-agent")])
        #expect(gauge.lastValue == 1)
        Telemetry.agentObservedInventoryRefused(agentName: "guard-agent", refused: false, factory: metrics)
        #expect(gauge.lastValue == 0)
    }

    // MARK: - Duration.asSeconds

    @Test("whole seconds convert exactly")
    func wholeSeconds() {
        #expect(Duration.seconds(5).asSeconds == 5.0)
        #expect(Duration.zero.asSeconds == 0.0)
    }

    @Test("sub-second durations carry fractional precision")
    func fractionalSeconds() {
        #expect(abs(Duration.milliseconds(250).asSeconds - 0.25) < 1e-9)
        #expect(abs(Duration.microseconds(1500).asSeconds - 0.0015) < 1e-9)
    }

    @Test("combined seconds and fraction sum together")
    func combined() {
        let duration = Duration.seconds(2) + Duration.milliseconds(500)
        #expect(abs(duration.asSeconds - 2.5) < 1e-9)
    }

    // MARK: - IPAMError.metricReason

    @Test("each IPAM error maps to a low-cardinality metric reason")
    func ipamMetricReasons() {
        #expect(IPAMService.IPAMError.poolExhausted(network: "n", subnet: "s").metricReason == "pool_exhausted")
        #expect(IPAMService.IPAMError.invalidSubnet("s").metricReason == "invalid_subnet")
        #expect(IPAMService.IPAMError.invalidGateway("g").metricReason == "invalid_gateway")
    }

    // MARK: - Desired-state poll dimensions

    @Test("desired-state requests map to two bounded poll modes")
    func desiredStatePollModes() {
        #expect(Telemetry.DesiredStatePollMode.from(ifNoneMatch: nil) == .unconditional)
        #expect(Telemetry.DesiredStatePollMode.from(ifNoneMatch: "\"etag\"") == .conditional)
        #expect(
            Set(Telemetry.DesiredStatePollMode.allCases.map(\.rawValue))
                == Set(["conditional", "unconditional"]))
    }

    // MARK: - Webhook delivery

    @Test("webhook queue snapshots record totals, per-subscription depth, and recovery zeroes")
    func webhookQueueSnapshot() throws {
        let metrics = TestMetrics()
        let backedUp = UUID(uuidString: "975C249E-7A7D-407D-9037-7264A8E0096F")!
        let empty = UUID(uuidString: "6E813091-35A4-4F58-84BD-42932BAC8A8B")!

        Telemetry.recordWebhookDeliveryQueue(
            pendingCount: 3,
            oldestPendingAgeSeconds: 42.5,
            droppedCount: 2,
            lastDroppedAt: Date(timeIntervalSince1970: 1_800_000_000),
            subscriptionIDs: [backedUp, empty],
            pendingBySubscription: [backedUp: 3],
            factory: metrics)

        let total = try metrics.expectGauge("strato_webhook_delivery_pending")
        let oldest = try metrics.expectGauge(
            "strato_webhook_delivery_oldest_pending_age_seconds")
        let dropped = try metrics.expectGauge("strato_webhook_delivery_dropped")
        let lastDropped = try metrics.expectGauge("strato_webhook_delivery_last_dropped_timestamp_seconds")
        let backedUpDepth = try metrics.expectGauge(
            "strato_webhook_delivery_subscription_pending",
            [("subscription_id", backedUp.uuidString)])
        let emptyDepth = try metrics.expectGauge(
            "strato_webhook_delivery_subscription_pending",
            [("subscription_id", empty.uuidString)])
        #expect(total.lastValue == 3)
        #expect(oldest.lastValue == 42.5)
        #expect(dropped.lastValue == 2)
        #expect(lastDropped.lastValue == 1_800_000_000)
        #expect(backedUpDepth.lastValue == 3)
        #expect(emptyDepth.lastValue == 0)

        Telemetry.recordWebhookDeliveryQueue(
            pendingCount: 0,
            oldestPendingAgeSeconds: nil,
            droppedCount: 0,
            lastDroppedAt: nil,
            subscriptionIDs: [backedUp, empty],
            pendingBySubscription: [:],
            factory: metrics)

        #expect(total.lastValue == 0)
        #expect(oldest.lastValue == 0)
        #expect(dropped.lastValue == 0)
        #expect(lastDropped.lastValue == 0)
        #expect(backedUpDepth.lastValue == 0)
        #expect(emptyDepth.lastValue == 0)

        Telemetry.removeWebhookDeliverySubscriptionQueueMetric(
            subscriptionID: backedUp, factory: metrics)
        #expect(throws: (any Error).self) {
            try metrics.expectGauge(
                "strato_webhook_delivery_subscription_pending",
                [("subscription_id", backedUp.uuidString)])
        }
    }

    @Test("webhook delivery counters accept aggregate pass counts")
    func webhookDeliveryCounters() throws {
        let metrics = TestMetrics()

        Telemetry.webhookDeliveryAttempted(count: 7, factory: metrics)
        Telemetry.webhookDeliveryFinished(result: .succeeded, count: 4, factory: metrics)
        Telemetry.webhookDeliveryFinished(result: .failed, count: 2, factory: metrics)
        Telemetry.webhookDeliveryFinished(result: .dead, factory: metrics)

        #expect(
            try metrics.expectCounter("strato_webhook_delivery_attempts_total").totalValue
                == 7)
        #expect(
            try metrics.expectCounter(
                "strato_webhook_delivery_results_total", [("result", "succeeded")]
            ).totalValue == 4)
        #expect(
            try metrics.expectCounter(
                "strato_webhook_delivery_results_total", [("result", "failed")]
            ).totalValue == 2)
        #expect(
            try metrics.expectCounter(
                "strato_webhook_delivery_results_total", [("result", "dead")]
            ).totalValue == 1)
    }

    // MARK: - Volume I/O limits

    @Test("volume I/O metrics aggregate bounded configured, applied, and observed values")
    func volumeIOMetrics() throws {
        let metrics = TestMetrics()
        Telemetry.recordVolumeIO(
            agentName: "compute-1",
            samples: [
                Telemetry.VolumeIOSample(
                    configured: VolumeIOLimits(iopsTotal: 1_000, bpsTotal: 10_000_000),
                    applied: VolumeIOLimits(iopsTotal: 1_000, bpsTotal: 10_000_000),
                    observedRate: VolumeIOObservedRate(
                        iops: 950, bytesPerSecond: 4_000_000)),
                Telemetry.VolumeIOSample(
                    configured: VolumeIOLimits(iopsTotal: 500),
                    applied: nil,
                    observedRate: nil),
            ],
            factory: metrics)

        let iops = [("agent", "compute-1"), ("dimension", "iops")]
        let bytes = [("agent", "compute-1"), ("dimension", "bytes_per_second")]
        #expect(
            try metrics.expectGauge("strato_volume_io_configured_limit_total", iops).lastValue
                == 1_500)
        #expect(
            try metrics.expectGauge("strato_volume_io_applied_limit_total", iops).lastValue
                == 1_000)
        #expect(
            try metrics.expectGauge("strato_volume_io_observed_rate_total", bytes).lastValue
                == 4_000_000)
        #expect(
            try metrics.expectGauge("strato_volume_io_configured_volumes", iops).lastValue == 2)
        #expect(
            try metrics.expectGauge("strato_volume_io_applied_volumes", iops).lastValue == 1)
        #expect(
            try metrics.expectGauge(
                "strato_volume_io_observed_at_ceiling_volumes", iops
            ).lastValue == 1)

        Telemetry.recordVolumeIO(agentName: "compute-1", samples: [], factory: metrics)
        #expect(
            try metrics.expectGauge("strato_volume_io_configured_limit_total", iops).lastValue == 0)
        #expect(
            try metrics.expectGauge("strato_volume_io_observed_rate_total", bytes).lastValue == 0)
    }

    // MARK: - Resource pressure and contention

    @Test("host metrics preserve availability and measured zero")
    func hostResourceTelemetryAvailability() throws {
        let metrics = TestMetrics()
        let some = PressureStallSample(
            average10: 17.5, average60: 8, average300: 3,
            totalMicroseconds: 2_500_000)
        let telemetry = HostResourceTelemetry(
            sampledAt: Date(timeIntervalSince1970: 1),
            health: .pressured,
            cpuPressure: .available(some: some, full: nil),
            memoryPressure: .unavailable,
            ioPressure: .unavailable,
            swapTotalBytes: .available(0),
            swapUsedBytes: .available(0),
            zswapStoredBytes: .unavailable,
            zswapPoolBytes: .unavailable,
            zramUsedBytes: .unavailable,
            majorFaultsTotal: .available(12),
            reclaimScannedPagesTotal: .available(8),
            reclaimReclaimedPagesTotal: .available(4),
            oomKillsTotal: .available(0),
            mglruEnabled: .available(false),
            swapInPagesTotal: .available(20),
            swapOutPagesTotal: .available(40),
            swapInPagesPerSecond: 2,
            swapOutPagesPerSecond: 4,
            memoryWarnings: ["swap_thrashing"])

        Telemetry.recordHostResourceTelemetry(
            agentID: "agent-1", telemetry: telemetry, factory: metrics)

        let base = [("agent_id", "agent-1")]
        #expect(try metrics.expectGauge("strato_agent_resource_health", base).lastValue == 2)
        #expect(
            try metrics.expectGauge(
                "strato_agent_pressure_average10_percent",
                base + [("resource", "cpu"), ("stall", "some")]
            ).lastValue == 17.5)
        #expect(
            try metrics.expectGauge(
                "strato_agent_pressure_total_seconds",
                base + [("resource", "cpu"), ("stall", "some")]
            ).lastValue == 2.5)
        #expect(try metrics.expectGauge("strato_agent_swap_in_pages_per_second", base).lastValue == 2)
        #expect(try metrics.expectGauge("strato_agent_swap_out_pages_per_second", base).lastValue == 4)
        #expect(
            try metrics.expectGauge("strato_agent_memory_warning", base + [("warning", "swap_thrashing")]).lastValue
                == 1)
        #expect(try metrics.expectGauge("strato_agent_memory_warning", base + [("warning", "oom_kill")]).lastValue == 0)
        #expect(try metrics.expectGauge("strato_agent_memory_profile_enabled", base).lastValue == 0)
        #expect(try metrics.expectGauge("strato_agent_swap_used_bytes", base).lastValue == 0)
        #expect(
            try metrics.expectGauge(
                "strato_agent_resource_signal_available",
                base + [("signal", "swap_used_bytes")]
            ).lastValue == 1)
        #expect(
            try metrics.expectGauge(
                "strato_agent_resource_signal_available",
                base + [("signal", "zswap_stored_bytes")]
            ).lastValue == 0)
        #expect(throws: (any Error).self) {
            try metrics.expectGauge("strato_agent_zswap_stored_bytes", base)
        }
    }

    @Test("workload metrics scale CPU time, export balloon stats, and remove finalized UUIDs")
    func workloadResourceTelemetryAndCleanup() throws {
        let metrics = TestMetrics()
        let telemetry = WorkloadResourceTelemetry(
            sampledAt: Date(timeIntervalSince1970: 2),
            health: .healthy,
            cgroupV2: .available,
            memoryCurrentBytes: .available(1_024),
            memoryEvents: WorkloadMemoryEventsTelemetry(
                availability: .available, low: 0, high: 3, max: 0,
                oom: 0, oomKill: 0, oomGroupKill: 0),
            memoryPressure: .available(
                some: PressureStallSample(
                    average10: 0.5, average60: 0.25, average300: 0.1,
                    totalMicroseconds: 1_000_000),
                full: nil),
            cpuPressure: .unavailable,
            ioPressure: .unavailable,
            cpuUsageMicroseconds: .available(2_500_000),
            cpuThrottledMicroseconds: .available(750_000),
            cpuThrottledPeriodsTotal: .available(9),
            guestStealMicroseconds: .unavailable)
        let balloon = VMMemoryStats(
            totalBytes: 8_192, availableBytes: 4_096, balloonActualBytes: 7_168)

        Telemetry.recordWorkloadResourceTelemetry(
            agentID: "agent-1", workloadID: "workload-1", kind: .vm,
            telemetry: telemetry, balloon: balloon, factory: metrics)

        let base = [
            ("agent_id", "agent-1"),
            ("workload_id", "workload-1"),
            ("kind", "vm"),
        ]
        #expect(
            try metrics.expectGauge("strato_workload_cpu_usage_seconds_total", base).lastValue
                == 2.5)
        #expect(
            try metrics.expectGauge("strato_workload_balloon_actual_bytes", base).lastValue
                == 7_168)
        #expect(
            try metrics.expectGauge(
                "strato_workload_resource_signal_available",
                base + [("signal", "guest_steal_microseconds_total")]
            ).lastValue == 0)
        #expect(throws: (any Error).self) {
            try metrics.expectGauge("strato_workload_guest_steal_seconds_total", base)
        }

        Telemetry.removeWorkloadResourceTelemetry(
            agentID: "agent-1", workloadID: "workload-1", kind: .vm,
            factory: metrics)

        #expect(throws: (any Error).self) {
            try metrics.expectGauge("strato_workload_cpu_usage_seconds_total", base)
        }
        #expect(throws: (any Error).self) {
            try metrics.expectGauge(
                "strato_workload_resource_signal_available",
                base + [("signal", "cpu_usage_microseconds_total")])
        }
    }

    // MARK: - Security-record delivery

    @Test("security-record losses carry stream, cause, and destination")
    func securityRecordLossCounter() throws {
        let metrics = TestMetrics()

        Telemetry.securityRecordsLost(
            stream: .audit,
            cause: .deliveryFailure,
            destination: .database,
            count: 3,
            factory: metrics)

        #expect(
            try metrics.expectCounter(
                "strato_security_records_lost_total",
                [
                    ("stream", "audit"),
                    ("cause", "delivery_failure"),
                    ("destination", "database"),
                ]
            ).totalValue == 3)
    }

    // MARK: - SchedulerService.placementOutcome

    @Test("scheduler errors classify as no_candidate")
    func placementOutcomeNoCandidate() {
        #expect(SchedulerService.placementOutcome(for: SchedulerError.noAvailableAgents) == "no_candidate")
        #expect(
            SchedulerService.placementOutcome(for: SchedulerError.architectureMismatch(required: .arm64))
                == "no_candidate")
    }

    @Test("any other error classifies as error")
    func placementOutcomeError() {
        struct Unexpected: Error {}
        #expect(SchedulerService.placementOutcome(for: Unexpected()) == "error")
    }
}

@Suite("host memory accounting metrics")
struct HostMemoryAccountingMetricsTests {
    @Test func reportsEveryOperandWithoutDoubleSubtraction() throws {
        let metrics = TestMetrics()
        let accounting = HostMemoryAccounting(
            physicalBytes: 8192, hostReservedBytes: 1024, workloadEffectiveBytes: 2048)
        Telemetry.recordHostMemoryAccounting(agentID: "host", accounting: accounting, factory: metrics)
        for (operand, bytes) in [
            ("physical", 8192), ("host_reserved", 1024), ("workload_effective", 2048), ("remaining_allocatable", 5120),
        ] {
            #expect(
                try metrics.expectGauge("strato_agent_memory_\(operand)_bytes", [("agent_id", "host")]).lastValue
                    == Double(bytes))
        }
    }
}
