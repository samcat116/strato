import Testing
import StratoAgentTestSupport
import Foundation
import Synchronization
@testable import StratoAgentCore
import StratoShared
import Logging

/// Regression coverage for issue #516: one hypervisor call that never returns
/// took the whole agent offline — it stopped processing control-plane messages
/// and stopped heartbeating, with no timeout, no watchdog and no error log.
///
/// The call that hung lived in the hypervisor SDK (a monitor continuation that
/// was never resumed) and was fixed there. These tests cover the agent-side
/// containment: hypervisor work is bounded, and a step that hangs anyway must
/// not take unrelated work down with it.
@Suite("Hypervisor Hang Resilience")
struct HypervisorHangResilienceTests {

    // MARK: - Stage budgets

    @Test("A hypervisor call that never returns is bounded by its stage budget")
    func budgetBoundsAHangingCall() async throws {
        let gate = Gate()

        var thrown: (any Error)?
        do {
            _ = try await StageBudget.run(seconds: 1, stage: "qmp-adopt") {
                // Stands in for the QMP greeting that never arrived.
                await gate.wait()
                return "unreachable"
            }
        } catch {
            thrown = error
        }
        await gate.release()

        let budgetError = thrown as? StageBudgetError
        #expect(budgetError != nil, "expected the stage budget to fire, got \(String(describing: thrown))")
        if case .exceeded(let stage, _) = budgetError {
            #expect(stage == "qmp-adopt")
        }
    }

    @Test("A stage that ignores cancellation still stops blocking the caller")
    func budgetEscapesNonCancellableWork() async throws {
        // The failure this guards is subtle: a task group awaits every child
        // before it rethrows, so cancelling a child parked on a
        // non-cancellation-aware continuation left the budget itself hung —
        // in exactly the scenario it exists to bound. A QMP round-trip that
        // never gets answered is precisely such a continuation.
        let stuck = UncancellableWork()

        var thrown: (any Error)?
        do {
            _ = try await StageBudget.run(seconds: 1, stage: "qmp-status", onTimeout: .abandon) {
                try await stuck.run()
            }
        } catch {
            thrown = error
        }

        let budgetError = thrown as? StageBudgetError
        #expect(budgetError != nil, "the budget must return even though the stage ignores cancellation")
        stuck.finish()
    }

    @Test("The default policy waits for a cancelled stage to unwind")
    func defaultPolicyWaitsForUnwind() async throws {
        // Side-effecting stages (image materialization) must not be left
        // running past their budget: a retry racing an abandoned attempt can
        // publish a truncated disk. So the default cancels and *waits*, and
        // the budget must not return before the stage has actually unwound.
        let unwound = Flag()

        var thrown: (any Error)?
        do {
            _ = try await StageBudget.run(seconds: 1, stage: "image materialization") {
                do {
                    // Cancellation-aware, like a well-behaved stage.
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    // Model the cleanup a real stage does on the way out
                    // (removing its staging file). Deliberately immune to
                    // cancellation: `try? await Task.sleep` returns instantly
                    // in an already-cancelled task, which would let this flag
                    // get set under either policy and make the test vacuous.
                    await Self.uncancellableDelay(milliseconds: 50)
                    unwound.set()
                    throw error
                }
            }
        } catch {
            thrown = error
        }

        #expect(thrown != nil)
        #expect(unwound.isSet, "the budget must not return before the stage unwound")
    }

    @Test("A responsive call passes its value straight through the budget")
    func budgetPassesThroughFastCalls() async throws {
        let value = try await StageBudget.run(seconds: 30, stage: "qmp-status") { "running" }
        #expect(value == "running")
    }

    @Test("Adoption and control budgets are bounded and ordered sensibly")
    func budgetsAreConfigured() {
        // The reported hang was an unbounded re-adoption, so this must have a
        // deadline at all. Observation (heartbeat reporting) has to be the
        // tightest: liveness cannot wait on hypervisor progress.
        #expect(StageBudget.adoptionSeconds > 0)
        #expect(StageBudget.hypervisorControlSeconds > 0)
        #expect(StageBudget.observationSeconds > 0)
        #expect(StageBudget.observationSeconds < StageBudget.adoptionSeconds)
        #expect(StageBudget.observationSeconds < StageBudget.hypervisorControlSeconds)
    }

    // MARK: - Reconcile lane isolation

    @Test("A VM whose step hangs does not stop another VM from converging")
    func hungWorkloadDoesNotBlockOtherWorkloads() async {
        let stuckVM = UUID()
        let healthyVM = UUID()

        let actuator = HangingActuator(hangFor: stuckVM.uuidString)
        let reconciler = Reconciler(
            actuator: actuator, queue: SerialTaskQueue(), logger: Logger(label: "test"),
            metadataStore: MetadataStore())

        await reconciler.apply(
            DesiredStateMessage(vms: [
                Self.desired(stuckVM),
                Self.desired(healthyVM),
            ]))

        // The healthy VM must converge on its own lane while the other is
        // wedged. Before the per-resource lanes this would have been a single
        // ordered pipeline and the hang would have starved everything behind it.
        let converged = await actuator.waitForCompletion(of: healthyVM.uuidString)
        #expect(converged, "the healthy VM should converge while another VM's step is hung")

        let stuckIsStillHung = await actuator.isStillRunning(stuckVM.uuidString)
        #expect(stuckIsStillHung, "the stuck VM's step should still be in flight")

        await actuator.release()
    }

    // MARK: - Fixtures

    private static func desired(_ vmId: UUID) -> DesiredVMState {
        DesiredVMState(
            vmId: vmId,
            hypervisorType: .qemu,
            spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)),
            desiredStatus: .running,
            generation: 1
        )
    }

    /// A releasable block. Models a call parked on something that only an
    /// external event can complete — which is what a QMP continuation waiting
    /// on a greeting is.
    private actor Gate {
        private var released = false

        func release() {
            released = true
        }

        /// Cancellation-aware on purpose: the budget cancels the operation task
        /// it gives up on, and a loop that swallowed that would spin hot rather
        /// than stop.
        func wait() async {
            while !released && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// A delay that elapses even inside a cancelled task, by parking on a
    /// non-throwing continuation that a detached timer resolves.
    private static func uncancellableDelay(milliseconds: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task.detached {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                continuation.resume()
            }
        }
    }

    /// Minimal thread-safe boolean for observing that cleanup ran.
    private final class Flag: Sendable {
        private let value = Mutex(false)

        func set() {
            value.withLock { $0 = true }
        }

        var isSet: Bool {
            value.withLock { $0 }
        }
    }

    /// Work parked on a continuation that cancellation cannot touch — the
    /// shape of an unanswered QMP round-trip. Only `finish()` releases it.
    private final class UncancellableWork: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, any Error>?
            var finished = false
        }
        private let state = Mutex(State())

        func run() async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let shouldResume = state.withLock { state -> Bool in
                    if state.finished { return true }
                    state.continuation = continuation
                    return false
                }
                if shouldResume {
                    continuation.resume()
                }
            }
        }

        func finish() {
            let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                state.finished = true
                let waiter = state.continuation
                state.continuation = nil
                return waiter
            }
            waiter?.resume()
        }
    }

    /// Actuator that hangs indefinitely on one VM and converges every other.
    private actor HangingActuator: ReconcileActuator {
        private let hangFor: String
        private let gate = Gate()
        private var completed: Set<String> = []
        private var running: Set<String> = []

        init(hangFor: String) {
            self.hangFor = hangFor
        }

        func presenceIsComplete() -> Bool { true }
        func observedPresence() -> [String: VMPresence] { [:] }
        func observedSizing() -> [String: VMSizing] { [:] }
        func observedNetworkSpecs() -> [String: [NetworkSpec]] { [:] }

        func adoptVM(_ item: ReconcileWorkItem) throws -> VMStatus { .running }
        func observedSandboxPresence() -> [String: SandboxPresence] { [:] }
        func adoptSandbox(_ item: ReconcileWorkItem) throws -> SandboxStatus {
            throw UnsupportedTestActuation.sandbox
        }
        func observedVolumePresence() -> [String: VolumePresence]? { [:] }
        func observedSnapshotPresence() -> [String: SnapshotPresence]? { [:] }
        func observedEdgeNonces() -> [String: AppliedEdgeNonces] { [:] }
        func recordAppliedEdges(_ item: ReconcileWorkItem, _ nonces: AppliedEdgeNonces) {}

        func perform(_ step: ReconcileStep, item: ReconcileWorkItem) async throws {
            if item.id == hangFor {
                running.insert(item.id)
                await gate.wait()
                return
            }
            if step == .boot {
                completed.insert(item.id)
            }
        }

        func convergenceDidChange() {}

        func isStillRunning(_ vmId: String) -> Bool {
            running.contains(vmId) && !completed.contains(vmId)
        }

        func release() async {
            await gate.release()
        }

        func waitForCompletion(of vmId: String, timeoutMillis: Int = 60_000) async -> Bool {
            var waited = 0
            while !completed.contains(vmId) && waited < timeoutMillis {
                try? await Task.sleep(for: .milliseconds(5))
                waited += 5
            }
            return completed.contains(vmId)
        }
    }
}
