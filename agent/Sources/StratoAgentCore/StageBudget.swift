import Foundation
import Synchronization

/// Per-stage time budgets for long VM operations (reconciliation phase 2,
/// issue #260). A multi-GB image download and a domain start have wildly
/// different legitimate durations, so each stage gets its own budget instead
/// of one hard-coded envelope around the whole operation.
public enum StageBudgetError: Error, LocalizedError, Sendable {
    case exceeded(stage: String, seconds: Int)

    public var errorDescription: String? {
        switch self {
        case .exceeded(let stage, let seconds):
            return "Stage \"\(stage)\" exceeded its \(seconds)s budget"
        }
    }
}

public enum StageBudget {
    /// Default budgets per stage of VM creation.
    public static let hypervisorSpawnSeconds = 60  // defining and starting a domain
    // A live hypervisor answers a status query in milliseconds; a bound here
    // keeps a dead or hung control channel from blocking the reconcile — and,
    // because status queries share the driver actor, from wedging every other
    // operation behind them.
    public static let statusQuerySeconds = 10
    // Lifecycle round-trips over the hypervisor's control channel (boot, pause,
    // resume, shutdown, disk hot-plug). Healthy calls answer in milliseconds.
    // The bound matters because these share the hypervisor actor with every
    // other operation, so an unbounded one wedges the whole backend (issue #516).
    public static let hypervisorControlSeconds = 30
    // Seeding a VM's UEFI variable store: one `qemu-img info` and one
    // `qemu-img convert` of a file in the hundreds of kilobytes (STR-188). Its
    // own constant rather than borrowing `hypervisorControlSeconds`, whose
    // budget is sized for a control-channel round trip and says as much —
    // this is local disk work that shares nothing with the hypervisor actor.
    public static let varstoreMaterializationSeconds = 30
    // Re-adopting an orphan: connect to its control socket and read status.
    // The reported hang was here — a connect that succeeded against a socket
    // whose peer never spoke, with nothing to time it out.
    public static let adoptionSeconds = 30
    // How long the agent may go without observing a hypervisor before it stops
    // waiting and reports its last known view instead. Liveness reporting must
    // not be hostage to hypervisor progress.
    public static let observationSeconds = 5
    // How long an observed-state report waits for the host's volumes before it
    // goes out without them. Well inside the heartbeat's budget for the whole
    // report, which carries the status of everything else too.
    public static let volumeReportSeconds = 5
    // A call that reaches the QEMU guest agent (issue #563), which libvirt
    // relays over the domain's `org.qemu.guest_agent.0` channel. qga is
    // unresponsive whenever the guest is not running the agent, so a timeout
    // here is the *normal* outcome, not the error path — the bound must be
    // short so guest-info and memory-stat probes fall back to their qga-less
    // behavior promptly instead of stalling the report. A live agent answers in
    // milliseconds.
    public static let guestAgentSeconds = 5
    // Setting a restored guest's clock through its agent (#2334). Longer than
    // the 5 seconds after which libvirt itself gives up on a silent agent, so
    // that no abandoned call is still in the way of the next attempt.
    public static let guestClockSeconds = 7
    // A full-VM checkpoint or restore (issue #564): QEMU writes (or reads) the
    // guest's entire RAM plus device state through a background job. The cost
    // scales with guest memory at disk speed, exactly like image
    // materialization, so it gets that envelope rather than the control-call
    // one — a 64 GiB guest legitimately takes minutes. Kept under the control
    // plane's own operation budget so the agent's verdict, not the sweep,
    // decides the operation.
    public static let checkpointSeconds = 1200

    /// What a budget does with an operation that is still running when the
    /// deadline passes. The right answer depends on whether the operation has
    /// side effects, so each call site states it.
    public enum TimeoutPolicy: Sendable {
        /// Cancel the operation and wait for it to unwind before throwing.
        ///
        /// The safe default, and correct whenever the operation touches shared
        /// state. Image materialization publishes through a deterministic
        /// staging path (`<disk>.partial`) and deletes any partial it finds on
        /// entry, so a retry racing an abandoned first attempt can delete that
        /// attempt's output mid-write and publish a truncated disk — which the
        /// `fileExists` idempotency check would then trust forever.
        ///
        /// The cost is that a stage ignoring cancellation holds the caller past
        /// its budget. For side-effecting work that is the better failure.
        case cancelAndWait

        /// Stop waiting at the deadline and leave the operation running.
        ///
        /// Correct only when the operation is inert *in its effects*, not
        /// merely idle while it waits. The test is what happens if the
        /// abandoned work completes a minute later, after the caller has
        /// reported failure and something has retried:
        ///
        /// - A status query or an adoption handshake resolves a continuation
        ///   nobody holds. Nothing observes it. Safe to abandon.
        /// - A `destroy`, a disk hot-plug, or a report send lands anyway —
        ///   mutating a guest, or transmitting a stale view — while the agent
        ///   has moved on. Not safe, however long it merely sat waiting.
        ///
        /// "It was parked on a continuation" describes the wait, not the
        /// command, and conflating the two is how side-effecting call sites
        /// end up here by mistake.
        case abandon
    }

    /// Run `operation`, failing with `StageBudgetError.exceeded` if it does not
    /// complete within `seconds`.
    ///
    /// See `TimeoutPolicy` for what happens to an operation that overruns; the
    /// default cancels and waits, which is safe for side-effecting stages but
    /// cannot bound a stage that ignores cancellation.
    public static func run<T: Sendable>(
        seconds: Int,
        stage: String,
        onTimeout policy: TimeoutPolicy = .cancelAndWait,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        switch policy {
        case .cancelAndWait:
            return try await runStructured(seconds: seconds, stage: stage, operation: operation)
        case .abandon:
            return try await runAbandoning(seconds: seconds, stage: stage, operation: operation)
        }
    }

    /// Structured: the task group cancels the operation and awaits its unwind,
    /// so no abandoned work can race a retry.
    private static func runStructured<T: Sendable>(
        seconds: Int,
        stage: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw StageBudgetError.exceeded(stage: stage, seconds: seconds)
            }
            guard let result = try await group.next() else {
                throw StageBudgetError.exceeded(stage: stage, seconds: seconds)
            }
            group.cancelAll()
            return result
        }
    }

    /// Unstructured: the operation runs in a task the caller can walk away
    /// from, which is the only way to bound a stage that ignores cancellation.
    /// A task group would await such a child forever — the budget itself would
    /// hang, in exactly the case it exists to bound.
    private static func runAbandoning<T: Sendable>(
        seconds: Int,
        stage: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let outcome = FirstOutcome<T>()

        // Inherits the caller's context (actor, priority, task locals) so the
        // stage behaves as if it ran inline.
        let work = Task {
            do {
                outcome.resolve(.success(try await operation()))
            } catch {
                outcome.resolve(.failure(error))
            }
        }
        // Detached: the deadline must fire even if the caller's executor is
        // the thing that is wedged.
        let deadline = Task.detached {
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            outcome.resolve(.failure(StageBudgetError.exceeded(stage: stage, seconds: seconds)))
        }
        defer {
            work.cancel()
            deadline.cancel()
        }

        return try await withTaskCancellationHandler {
            try await outcome.value()
        } onCancel: {
            outcome.resolve(.failure(CancellationError()))
        }
    }
}

/// A one-shot result slot: the first of the operation, the deadline, or
/// cancellation to resolve it wins, and later resolutions are ignored.
///
/// Registration and resolution share one lock so a deadline that fires before
/// the caller parks cannot slip through the gap — the caller then observes the
/// stored result instead of waiting for a resolution that already happened.
private final class FirstOutcome<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, any Error>?
        var continuation: CheckedContinuation<T, any Error>?
    }

    private let state = Mutex(State())

    func resolve(_ value: Result<T, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<T, any Error>? in
            guard state.result == nil else { return nil }
            state.result = value
            let waiter = state.continuation
            state.continuation = nil
            return waiter
        }
        waiter?.resume(with: value)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state -> Result<T, any Error>? in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }
}
