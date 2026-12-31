import Libvirt
import Logging
import Metrics
import MetricsTestKit
import StratoAgentTestSupport
import StratoShared
import Synchronization
import Testing
import Tracing

@testable import StratoAgentCore

import struct Foundation.UUID

@Suite("Agent telemetry")
struct AgentTelemetryTests {
    /// A host with no workloads, whose steps succeed until told otherwise.
    private actor Host: ReconcileActuator {
        private var vms: [String: VMPresence] = [:]
        private var failure: (step: ReconcileStep, error: any Error)?
        private(set) var finishedPasses = 0

        init(failing step: ReconcileStep? = nil, with error: (any Error)? = nil) {
            if let step, let error { failure = (step, error) }
        }

        func presenceIsComplete() -> Bool { true }
        func observedPresence() -> [String: VMPresence] { vms }
        func observedSizing() -> [String: VMSizing] { [:] }
        func observedNetworkSpecs() -> [String: [NetworkSpec]] { [:] }
        func adoptVM(_ item: ReconcileWorkItem) -> VMStatus { .running }
        func observedSandboxPresence() -> [String: SandboxPresence] { [:] }
        func adoptSandbox(_ item: ReconcileWorkItem) throws -> SandboxStatus {
            throw UnsupportedTestActuation.sandbox
        }
        func observedVolumePresence() -> [String: VolumePresence]? { [:] }
        func observedSnapshotPresence() -> [String: SnapshotPresence]? { [:] }
        func observedEdgeNonces() -> [String: AppliedEdgeNonces] { [:] }
        func recordAppliedEdges(_ item: ReconcileWorkItem, _ nonces: AppliedEdgeNonces) {}
        func convergenceDidChange() { finishedPasses += 1 }

        func perform(_ step: ReconcileStep, item: ReconcileWorkItem) throws {
            if let failure, failure.step == step { throw failure.error }
            AgentTelemetry.recordBackendCall(
                .libvirt, operation: "define", outcome: .ok, elapsed: .milliseconds(250))
            vms[item.id] = .managed(step == .boot ? .running : .created)
        }
    }

    /// Applies one sync that asks for a running VM and returns what was
    /// measured once the pass has been published.
    @discardableResult
    private func measureOnePass(
        _ host: Host, vmID: UUID = UUID(), trace: WorkloadRequestTrace? = nil
    ) async throws -> TestMetrics {
        let metrics = TestMetrics()
        let reconciler = Reconciler(
            actuator: host, queue: SerialTaskQueue(), logger: Logger(label: "test"),
            metadataStore: MetadataStore())
        let vm = DesiredVMState(
            vmId: vmID, hypervisorType: .qemu,
            spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)),
            desiredStatus: .running, generation: 1)
        var message = DesiredStateMessage(vms: [vm])
        if let trace { message.requestTraces.values = [trace] }
        await withMetricsFactory(metrics) { await reconciler.apply(message) }
        for _ in 0..<12_000 where !metrics.timers.contains(where: { $0.label == AgentTelemetry.reconcileDuration }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // A VM that waits is planned again at once, so there may be more already.
        #expect(await host.finishedPasses >= 1)
        return metrics
    }

    private func items(_ metrics: TestMetrics, _ state: String, kind: String = "vm") throws -> Double? {
        try metrics.expectGauge(AgentTelemetry.reconcileItems, [("kind", kind), ("state", state)]).lastValue
    }

    /// The gauges are published right after the pass is timed. One that waits is
    /// planned again at once, so its gauge can have moved on by the next look.
    private func waitForItems(_ metrics: TestMetrics, _ state: String, toReach count: Double) async throws {
        for _ in 0..<12_000 {
            if try items(metrics, state) == count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("No \(count) VMs \(state)")
    }

    @Test("A VM that converges is timed as a whole, per step and in the queue")
    func convergedPass() async throws {
        let metrics = try await measureOnePass(Host())

        let pass = try metrics.expectTimer(
            AgentTelemetry.reconcileDuration, [("kind", "vm"), ("outcome", "ok")])
        #expect(pass.values.count == 1)
        for step in ["create", "boot"] {
            let timer = try metrics.expectTimer(
                AgentTelemetry.reconcileStepDuration, [("kind", "vm"), ("step", step), ("outcome", "ok")])
            #expect(timer.values.count == 1)
        }
        let queued = try metrics.expectTimer(AgentTelemetry.reconcileQueueDuration, [("kind", "vm")])
        #expect(queued.values.count == 1)

        try await waitForItems(metrics, "running", toReach: 0)
        // Kinds with no work report zero too, so a graph never shows a gap
        // where it should show an idle host.
        for kind in ["vm", "sandbox", "volume", "volume_snapshot", "vm_checkpoint", "sandbox_snapshot"] {
            for state in ["queued", "running", "waiting", "failing"] {
                #expect(try items(metrics, state, kind: kind) == 0)
            }
        }
    }

    @Test("A failed step is counted by its kind of failure, and the VM as failing")
    func failedPass() async throws {
        struct Broken: Error {}
        let metrics = try await measureOnePass(Host(failing: .boot, with: Broken()))

        _ = try metrics.expectTimer(
            AgentTelemetry.reconcileStepDuration, [("kind", "vm"), ("step", "create"), ("outcome", "ok")])
        _ = try metrics.expectTimer(
            AgentTelemetry.reconcileStepDuration, [("kind", "vm"), ("step", "boot"), ("outcome", "transient")])
        _ = try metrics.expectTimer(
            AgentTelemetry.reconcileDuration, [("kind", "vm"), ("outcome", "transient")])
        try await waitForItems(metrics, "failing", toReach: 1)
        #expect(try items(metrics, "running") == 0)
    }

    @Test("A VM that waits for another component is waiting, not failing")
    func waitingPass() async throws {
        let metrics = try await measureOnePass(
            Host(failing: .boot, with: ConvergenceError.sourceNotReady("the switch does not exist yet")))

        _ = try metrics.expectTimer(
            AgentTelemetry.reconcileDuration, [("kind", "vm"), ("outcome", "waiting")])
        try await waitForItems(metrics, "waiting", toReach: 1)
        #expect(try items(metrics, "failing") == 0)
    }

    @Test(
        "A backend call is timed under what ended it",
        arguments: [
            (nil, "ok"),
            (CancellationError(), "cancelled"),
            (StageBudgetError.exceeded(stage: "attach", seconds: 1), "timeout"),
            (ConvergenceError.sourceNotReady("no switch"), "refused"),
            (HypervisorServiceError.diskError("full"), "error"),
        ] as [((any Error)?, String)])
    func backendCallOutcome(error: (any Error)?, outcome: String) async throws {
        let metrics = TestMetrics()
        try? await withMetricsFactory(metrics) {
            try await AgentTelemetry.timed(.network, operation: "attach") {
                if let error { throw error }
            }
        }
        #expect(metrics.timers.count == 1)
        _ = try metrics.expectTimer(
            AgentTelemetry.backendCallDuration,
            [("backend", "network"), ("operation", "attach"), ("outcome", outcome)])
    }

    // MARK: - Traces (STR-463)

    private func trace(of vmID: UUID, generation: Int64, traceID: String) -> WorkloadRequestTrace {
        WorkloadRequestTrace(
            kind: .vm, workloadId: vmID, generation: generation,
            traceparent: "00-\(traceID)-00f067aa0ba902b7-01")
    }

    private func makeTraceID() -> String { UUID().uuidString.replacing("-", with: "").lowercased() }

    @Test("What the agent does for a request is in the trace of that request")
    func workJoinsTheRequest() async throws {
        let tracer = TestTracer.shared
        let vmID = UUID()
        let traceID = makeTraceID()
        try await measureOnePass(Host(), vmID: vmID, trace: trace(of: vmID, generation: 1, traceID: traceID))

        let spans = tracer.spans(inTrace: traceID)
        let pass = try #require(spans.first { $0.operationName == "reconcile vm" })
        #expect(pass.spanContext.parentSpanID == "00f067aa0ba902b7")
        #expect(pass.attributes["strato.workload.id"]?.toSpanAttribute() == .string(vmID.uuidString))
        #expect(pass.attributes["strato.outcome"]?.toSpanAttribute() == .string("ok"))
        for name in ["vm create", "vm boot"] {
            let step = try #require(spans.first { $0.operationName == name })
            #expect(step.spanContext.parentSpanID == pass.spanContext.spanID)
            // The call was timed where it ended, and still has its real length.
            let call = try #require(spans.first { $0.spanContext.parentSpanID == step.spanContext.spanID })
            #expect(call.operationName == "libvirt define")
            #expect(
                call.endInstant.nanosecondsSinceEpoch - call.startInstant.nanosecondsSinceEpoch == 250_000_000)
        }
        #expect(spans.count == 5)
    }

    @Test("Work that no request is waiting for starts a trace of its own")
    func otherWorkStaysApart() async throws {
        let tracer = TestTracer.shared
        let vmID = UUID()
        let traceID = makeTraceID()
        // The request behind an older generation is not what this work is for.
        try await measureOnePass(Host(), vmID: vmID, trace: trace(of: vmID, generation: 0, traceID: traceID))

        #expect(tracer.spans(inTrace: traceID).isEmpty)
        let pass = try #require(
            tracer.spans(named: "reconcile vm").first {
                $0.attributes["strato.workload.id"]?.toSpanAttribute() == .string(vmID.uuidString)
            })
        #expect(pass.spanContext.parentSpanID == nil)
        #expect(tracer.spans(inTrace: pass.spanContext.traceID).count == 5)
    }

    @Test("A step that fails is marked as failed in the trace")
    func failureIsVisible() async throws {
        struct Broken: Error {}
        let vmID = UUID()
        let traceID = makeTraceID()
        let tracer = TestTracer.shared
        try await measureOnePass(
            Host(failing: .boot, with: Broken()), vmID: vmID,
            trace: trace(of: vmID, generation: 1, traceID: traceID))

        let spans = tracer.spans(inTrace: traceID)
        #expect(spans.first { $0.operationName == "reconcile vm" }?.status?.code == .error)
        #expect(spans.first { $0.operationName == "vm boot" }?.errors.count == 1)
        #expect(spans.first { $0.operationName == "vm create" }?.status == nil)
    }

    @Test("A backend call outside of any traced work starts no trace")
    func pollingIsNotTraced() {
        let tracer = TestTracer.shared
        let operation = "stats-\(UUID().uuidString)"
        AgentTelemetry.recordBackendCall(.libvirt, operation: operation, outcome: .ok, elapsed: .zero)
        #expect(tracer.spans(named: "libvirt \(operation)").isEmpty)
    }

    @Test("What libvirt answers is told apart from what libvirt fails at")
    func libvirtOutcomes() {
        func daemon(_ code: LibvirtErrorCode) -> LibvirtError {
            LibvirtError(code: code, domain: 10, message: "from the daemon", level: .error)
        }
        #expect(LibvirtFailure.callOutcome(daemon(.noDomain)) == .refused)
        #expect(LibvirtFailure.callOutcome(daemon(.noDomainSnapshot)) == .refused)
        #expect(LibvirtFailure.callOutcome(daemon(.operationInvalid)) == .refused)
        #expect(LibvirtFailure.callOutcome(daemon(.agentUnresponsive)) == .refused)
        #expect(LibvirtFailure.callOutcome(daemon(.internalError)) == .error)
        #expect(LibvirtFailure.callOutcome(daemon(.operationTimeout)) == .timeout)
        #expect(LibvirtFailure.callOutcome(HypervisorServiceError.timeout("create")) == .timeout)
        #expect(LibvirtFailure.callOutcome(CancellationError()) == .cancelled)
        #expect(LibvirtFailure.callName("libvirt-create") == "create")
    }
}
