import Libvirt
import Logging
import Metrics
import MetricsTestKit
import StratoAgentTestSupport
import StratoShared
import Synchronization
import Testing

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
            vms[item.id] = .managed(step == .boot ? .running : .created)
        }
    }

    /// Applies one sync that asks for a running VM and returns what was
    /// measured once the pass has been published.
    private func measureOnePass(_ host: Host) async throws -> TestMetrics {
        let metrics = TestMetrics()
        let reconciler = Reconciler(
            actuator: host, queue: SerialTaskQueue(), logger: Logger(label: "test"),
            metadataStore: MetadataStore())
        let vm = DesiredVMState(
            vmId: UUID(), hypervisorType: .qemu,
            spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)),
            desiredStatus: .running, generation: 1)
        await withMetricsFactory(metrics) {
            await reconciler.apply(DesiredStateMessage(vms: [vm]))
        }
        for _ in 0..<1_000 where !metrics.timers.contains(where: { $0.label == AgentTelemetry.reconcileDuration }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // A VM that waits is planned again at once, so there may be more already.
        #expect(await host.finishedPasses >= 1)
        return metrics
    }

    private func items(_ metrics: TestMetrics, _ state: String, kind: String = "vm") throws -> Double? {
        try metrics.expectGauge(AgentTelemetry.reconcileItems, [("kind", kind), ("state", state)]).lastValue
    }

    /// The gauges are published right after the pass is timed.
    private func waitForItems(_ metrics: TestMetrics, _ state: String, toReach count: Double) async throws {
        for _ in 0..<1_000 where try items(metrics, state) != count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try items(metrics, state) == count)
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
