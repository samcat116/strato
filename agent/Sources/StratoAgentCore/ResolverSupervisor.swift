import Foundation
import Logging

/// A running resolver, from the agent's side.
public protocol ResolverHandle: Sendable {
    /// False once the child has exited, however it exited.
    var isRunning: Bool { get }
    var processIdentifier: Int32 { get }
    /// When the child exited, or nil while it is still running.
    ///
    /// The *moment* matters, not just the fact: the failure counter is cleared
    /// by a run that lasted, and delivery of the host's exit observation can lag
    /// the exit itself. Measuring to the moment it was handled would make a
    /// child that died instantly look like one that ran for minutes, which is
    /// the same bug as resetting the counter on a successful spawn, reached a
    /// different way.
    var exitedAt: Date? { get }
    /// SIGTERM, then SIGKILL after a grace period.
    func terminate() async
}

/// A resolver a previous incarnation of this agent left running.
public struct AdoptableResolver: Sendable, Equatable {
    public let pid: Int32
    /// Whether it runs another program than this agent would start, as after an
    /// update of CoreDNS.
    public let isOutdated: Bool

    public init(pid: Int32, isOutdated: Bool = false) {
        self.pid = pid
        self.isOutdated = isOutdated
    }
}

/// Everything the supervisor does that touches the host.
///
/// Injected for `MetadataServerSpawning`'s reason, and it is the same reason
/// twice over: the half of a supervisor worth asserting is the half that
/// *stops* things, and none of it can be reached from a test while the actor
/// forks processes and writes files directly. Adoption after a restart, the
/// stop/reconcile race, and whether the failure counter actually counts
/// failures are all lifecycle questions, not process questions.
public protocol ResolverHosting: Sendable {
    /// Write the rendered Corefile and zone files, and sweep any file the
    /// rendering no longer contains. Throws so a failed write can block the
    /// start that would otherwise run against a half-written Corefile.
    func writeConfiguration(_ resolver: DesiredResolver, root: String) throws
    /// Remove the resolver's directory entirely.
    func removeConfiguration(root: String)
    /// Start CoreDNS in the host namespace and invoke `onExit` once it exits.
    func spawn(
        root: String, onExit: @escaping @Sendable () async -> Void
    ) throws -> any ResolverHandle
    /// A resolver a previous agent process left running, recovered from the pid
    /// file under `root`. Returned only when the pid is alive *and* is this
    /// agent's CoreDNS; otherwise the reconcile must not signal that PID.
    func adoptable(root: String) -> AdoptableResolver?
    func isAlive(pid: Int32, root: String) -> Bool
    /// Signal a process this agent did not fork, and so holds no handle for.
    func terminate(pid: Int32, root: String) async
    /// Leave the resolver to the next agent, and have it stopped if none takes
    /// over until `latest`, or in time (`ResolverHandover`). Throws if that can't
    /// be promised.
    func handOver(pid: Int32, root: String, latest: TimeInterval?) async throws
    /// Take over what an earlier agent handed over, and return its deadline.
    func claim(root: String) async throws -> TimeInterval?
}

/// Schedules one resolver restart and returns a cancellation action.
///
/// The production scheduler sleeps on the continuous clock. Tests replace it
/// with a controllable clock that runs due work inline, so crossing the backoff
/// boundary never depends on wall time or cooperative-executor timing.
struct ResolverRestartScheduler: Sendable {
    typealias Operation = @Sendable () async -> Void
    typealias Cancellation = @Sendable () -> Void

    private let scheduleOperation: @Sendable (Date, @escaping Operation) -> Cancellation

    init(_ scheduleOperation: @escaping @Sendable (Date, @escaping Operation) -> Cancellation) {
        self.scheduleOperation = scheduleOperation
    }

    func schedule(at deadline: Date, operation: @escaping Operation) -> Cancellation {
        scheduleOperation(deadline, operation)
    }

    static let continuous = ResolverRestartScheduler { deadline, operation in
        let task = Task {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
        return { task.cancel() }
    }
}

/// Runs the single CoreDNS that serves every resolver-enabled network on this
/// host (STR-40).
///
/// The lifecycle half of the resolver. What to render lives in
/// `CoreDNSZoneRenderer` and what to do lives in `ResolverSupervisionPolicy`;
/// this owns the state machine between them, and delegates every host effect to
/// `ResolverHosting` so the state machine is testable.
///
/// ## Why one process for the whole host
///
/// The resolver terminates in the **host** namespace (`ResolverHostPortPlan`),
/// which is what gives it egress to forward with — see ADR 0008. One namespace
/// means one process can bind every network's addresses, and CoreDNS keys a
/// server block on its zone *and* its `bind` addresses, so two networks can
/// serve the same zone name with different contents from it. The addresses
/// being distinct per network is what makes that work.
///
/// It also concentrates the blast radius, which is why nothing routine here
/// restarts the process: a restart is a resolution gap for *every* network on
/// the host, so a config change is written and left to the Corefile's `reload`.
///
/// ## Why this is not part of the network reconcile's authority half
///
/// A resolver serves the guests on *this* host, so it runs wherever they do,
/// including on agents that may not author topology. Its input is the same
/// per-NIC opt-out the chassis namespace uses, and it converges alongside it —
/// before the authority guard.
public actor ResolverSupervisor {
    private let root: String
    private let host: any ResolverHosting
    private let now: @Sendable () -> Date
    private let restartScheduler: ResolverRestartScheduler
    private let logger: Logger

    private var state = ResolverState()
    private var adopted = false
    private var shutDown = false
    private var claimed = false
    /// The previous agent's deadline, while this one has claimed the resolver
    /// but not synced yet.
    private var claimedDeadline: TimeInterval?
    private var scheduledRestart: (deadline: Date, cancel: ResolverRestartScheduler.Cancellation)?
    /// An exit callback for this child is expected because the supervisor is
    /// deliberately terminating it, not because CoreDNS failed.
    private var stoppingChildID: UUID?

    private struct ResolverState {
        var handle: (any ResolverHandle)?
        /// A process this agent did not fork — one a previous incarnation
        /// started and this one adopted. There is no handle for it, so liveness
        /// is probed by pid instead.
        var adoptedPID: Int32?
        var configurationDigest: String?
        /// Why the last configuration could not be written, while that still holds.
        var configurationFailure: String?
        /// The inputs the cached rendering was built from, so an unchanged host
        /// skips the render entirely — see `ResolverRenderKey`.
        var renderKey: ResolverRenderKey?
        /// The last rendering, reused whenever `renderKey` still matches.
        var rendering: DesiredResolver?
        var consecutiveFailures = 0
        /// When the current child was started, so an exit can be judged against
        /// how long it survived rather than against the fact that `fork`
        /// succeeded. See `recordExit`.
        var startedAt: Date?
        /// Identifies the child whose asynchronous exit callback is current.
        /// A callback from an older child must not mutate a replacement's state.
        var childID: UUID?
        /// When a restart may next be attempted. Nil means immediately.
        var nextStartAllowedAt: Date?

        /// Whether something is serving right now.
        ///
        /// The adopted arm is load-bearing: without it an adopted CoreDNS reads
        /// as "not running" on the first reconcile after an agent restart, and
        /// the supervisor starts a **second** one — which then fails to bind and
        /// crash-loops beside a healthy one. With a single host-wide process
        /// that second start would take DNS away from every network at once,
        /// so it matters more here than it did per network.
        func isRunning(isAlive: (Int32) -> Bool) -> Bool {
            if let handle { return handle.isRunning }
            if let adoptedPID { return isAlive(adoptedPID) }
            return false
        }
    }

    public init(
        root: String,
        host: any ResolverHosting,
        now: @escaping @Sendable () -> Date = Date.init,
        logger: Logger
    ) {
        self.root = root
        self.host = host
        self.now = now
        self.restartScheduler = .continuous
        self.logger = logger
    }

    init(
        root: String,
        host: any ResolverHosting,
        now: @escaping @Sendable () -> Date,
        restartScheduler: ResolverRestartScheduler,
        logger: Logger
    ) {
        self.root = root
        self.host = host
        self.now = now
        self.restartScheduler = restartScheduler
        self.logger = logger
    }

    /// Converge this host's resolver toward `request`.
    ///
    /// Nil ≙ a sync with no opinion, which stops nothing — the contract every
    /// other level-triggered list in the agent carries, and the one that matters
    /// most here: a control plane that cannot describe this host must not take
    /// DNS away from every network on it. A request with no networks *is* an
    /// opinion and stops the process.
    ///
    /// `addressesAppeared` says that this pass gave the host an address that
    /// CoreDNS binds. The exits so far were most likely about that address, so
    /// the resolver starts now instead of waiting out a delay that has grown to
    /// a minute (STR-581). The failures still count until a run lasts, so if
    /// something else is wrong the delay goes on growing.
    public func reconcile(_ request: ResolverRenderRequest?, addressesAppeared: Bool = false) async {
        guard !shutDown else { return }
        guard let request else { return }
        // First, or the process that waits for the deadline could stop what this
        // has just adopted.
        await claim()
        guard !shutDown else { return }
        claimedDeadline = nil
        if adoptFromDisk() {
            // The gap is as long as CoreDNS takes to start. Nothing else would
            // ever put a new version of it to use.
            logger.info("Replacing the host resolver, because its program has changed")
            await stop()
            guard !shutDown else { return }
        }

        // The host callback normally records an exit immediately. Keep this
        // level-triggered check as a fallback: observed host state remains the
        // authority if callback delivery was delayed or lost during shutdown.
        if state.handle?.isRunning == false { recordExit() }

        // Render only what moved. The key folds in every network's per-zone
        // `recordsHash` and its three other inputs, so a steady-state sync —
        // which is nearly all of them — costs a few string comparisons instead
        // of rebuilding every zone file on the host.
        let key = request.renderKey
        if state.renderKey != key || state.rendering == nil {
            state.rendering = request.render()
            state.renderKey = key
        }
        guard let desired = state.rendering else { return }

        // A pending restart was scheduled for an earlier non-empty desired
        // state. Once the host serves no resolver-enabled network, that work is
        // no longer authorized even if there is no live process for `.stop` to
        // reap.
        if desired.servesNothing { cancelScheduledRestart() }

        if addressesAppeared {
            state.nextStartAllowedAt = nil
            cancelScheduledRestart()
        }

        _ = await applyActions(for: desired)
    }

    /// End supervision and leave the resolver to the next agent, so that VMs can
    /// look up names while the agent restarts (#1963).
    ///
    /// Whether another agent will come is unknown here, even after an update. So
    /// the resolver only stays if it is certain to be stopped when none does. A
    /// host that is emptied has stopped it already, at the sync that said so.
    ///
    /// An agent that the control plane rejected after it had claimed the resolver
    /// gives back the time it found, or it could keep old names forever by
    /// failing again and again.
    public func handOver(afterRejection: Bool = false) async {
        guard !shutDown else { return }
        shutDown = true
        cancelScheduledRestart()
        _ = adoptFromDisk()
        guard let pid = dependencyProcessID() else { return await stop() }
        do {
            try await host.handOver(pid: pid, root: root, latest: afterRejection ? claimedDeadline : nil)
            logger.info(
                "Leaving the host resolver to the next agent",
                metadata: [
                    "pid": .stringConvertible(pid), "limitSeconds": .stringConvertible(Int(ResolverHandover.limit)),
                ])
        } catch {
            logger.warning(
                "Can't leave the host resolver to the next agent; stopping it",
                metadata: ["error": .string(error.localizedDescription)])
            await stop()
        }
    }

    /// Keeps the resolver of the previous agent, also when there was no sync yet.
    /// An agent that is up but can't reach the control plane, or Open vSwitch,
    /// doesn't take DNS away from its VMs either.
    public func claim() async {
        guard !shutDown, !claimed else { return }
        do {
            let deadline = try await host.claim(root: root)
            // Another call may have been first while this one waited.
            guard !claimed else { return }
            claimed = true
            claimedDeadline = deadline
        } catch {
            logger.warning(
                "Could not take over the host resolver yet",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    /// Whether this host is serving. For tests and the agent's diagnostics.
    public func isServing() -> Bool { state.isRunning { host.isAlive(pid: $0, root: root) } }

    /// Consecutive failures recorded. Exposed so the escalation this counter
    /// drives is assertable — it was not, and a bug that made the whole backoff
    /// unreachable survived because of it.
    public func failures() -> Int { state.consecutiveFailures }

    /// Identity of the resolver the supervisor actually owns. The runtime
    /// rechecks this after a version probe so replacement never reports a
    /// previous child's image as the current daemon.
    public func dependencyProcessID() -> Int32? {
        guard isServing() else { return nil }
        return state.handle?.processIdentifier ?? state.adoptedPID
    }

    /// What to report about CoreDNS on this host.
    public func dependencyStatus() -> CoreDNSDependencyModule.Status {
        // Failures stay recorded after the last network that needs a resolver is
        // gone, so what is wanted comes first.
        guard let desired = state.rendering, !desired.servesNothing else { return .idle }
        // The resolver then doesn't start, or goes on with old names, and neither
        // counts as a failed start.
        if let failure = state.configurationFailure { return .unconfigured(reason: failure) }
        if isServing() { return .serving }
        return state.consecutiveFailures == 0 ? .idle : .failing(count: state.consecutiveFailures)
    }

    private func observedState() -> ObservedResolver {
        ObservedResolver(
            pid: state.handle?.processIdentifier ?? state.adoptedPID,
            running: state.isRunning(isAlive: { host.isAlive(pid: $0, root: root) }),
            configurationDigest: state.configurationDigest,
            consecutiveFailures: state.consecutiveFailures)
    }

    // MARK: - Effects

    /// Apply policy actions in their declared order. A failed write stops the
    /// pass so `.start` can never run against a missing or partial Corefile.
    /// The return value lets a scheduled restart retain autonomous ownership
    /// of the retry when the write at its deadline fails.
    private func applyActions(for desired: DesiredResolver) async -> Bool {
        guard !shutDown else { return true }
        for action in ResolverSupervisionPolicy.actions(
            desired: desired, observed: observedState())
        {
            switch action {
            case .writeConfiguration:
                guard write(desired) else { return false }
            case .start: start(desired)
            case .stop: await stop()
            }
        }
        return true
    }

    private func write(_ desired: DesiredResolver) -> Bool {
        do {
            try host.writeConfiguration(desired, root: root)
            state.configurationDigest = desired.configurationDigest
            state.configurationFailure = nil
            for diagnostic in desired.diagnostics {
                logger.warning(
                    "Resolver zone rendering skipped a record", metadata: ["detail": .string(diagnostic)])
            }
            return true
        } catch {
            logger.error(
                "Failed to write resolver configuration",
                metadata: ["error": .string(error.localizedDescription)])
            // Leave the digest unset so the next pass rewrites and retries
            // rather than believing the files on disk match what was rendered.
            state.configurationDigest = nil
            state.configurationFailure = error.localizedDescription
            return false
        }
    }

    private func start(_ desired: DesiredResolver) {
        guard !shutDown else { return }
        if let allowed = state.nextStartAllowedAt, allowed > now() {
            // Still inside the backoff window. Returning silently is deliberate:
            // this runs on every sync, and a log line per suppressed retry would
            // drown the one that explains the failure.
            scheduleRestart(at: allowed)
            return
        }
        // A scheduled retry and an ordinary desired-state reconcile can become
        // runnable together. Actor isolation serializes them, and this liveness
        // check makes the second arrival a no-op rather than a second CoreDNS.
        guard !state.isRunning(isAlive: { host.isAlive(pid: $0, root: root) }) else {
            cancelScheduledRestart()
            return
        }
        // Nothing was written yet — the write failed, and starting CoreDNS
        // against a missing or half-written Corefile is how a crash loop starts.
        guard state.configurationDigest != nil else { return }

        do {
            let childID = UUID()
            let handle = try host.spawn(root: root) { [weak self] in
                await self?.recordExit(childID: childID)
            }
            state.handle = handle
            state.adoptedPID = nil
            state.startedAt = now()
            state.childID = childID
            state.nextStartAllowedAt = nil
            cancelScheduledRestart()
            // Deliberately *not* clearing `consecutiveFailures` here. A
            // successful `fork` proves nothing: the failures this backoff exists
            // for spawn cleanly and exit a moment later, so clearing on spawn
            // pins the delay at its first step and the crash-loop threshold is
            // never reached. Only a run that lasted clears it — see `recordExit`.
            logger.info(
                "Started the host resolver",
                metadata: ["pid": .stringConvertible(handle.processIdentifier)])
        } catch {
            state.consecutiveFailures += 1
            state.nextStartAllowedAt = now().addingTimeInterval(
                delaySeconds(state.consecutiveFailures))
            if let deadline = state.nextStartAllowedAt { scheduleRestart(at: deadline) }
            log(failure: error.localizedDescription)
        }
    }

    /// Records the current child's exit and schedules its next bounded retry.
    ///
    /// **The failure counter is cleared by a run, never by a spawn.** The
    /// failures this backoff exists for — a Corefile CoreDNS refuses to parse,
    /// an address it cannot bind — `fork` perfectly well and exit a moment
    /// later, so resetting on a successful spawn would pin the delay at its
    /// first step and `crashLoopThreshold` would never be reached. Judging the
    /// exit by how long the child survived is what makes the escalation
    /// reachable, and it still forgives the ordinary case.
    private func recordExit(childID: UUID? = nil) {
        // The callback may arrive after a newer child was started. Only the
        // child that still owns state is allowed to advance the failure budget.
        guard !shutDown else { return }
        if let childID, state.childID != childID { return }
        // `terminate` suspends while the process exits, so its callback can
        // re-enter this actor before `stop` resumes. That is an intentional exit,
        // not a crash, and must never arm a restart behind the stop operation.
        if let currentChildID = state.childID, currentChildID == stoppingChildID { return }
        guard state.handle?.isRunning == false else { return }
        let exitedAt = state.handle?.exitedAt ?? now()
        let ranFor = state.startedAt.map { exitedAt.timeIntervalSince($0) } ?? 0
        state.handle = nil
        state.startedAt = nil
        state.childID = nil
        if ResolverSupervisionPolicy.runProvedHealthy(ranForSeconds: ranFor) {
            state.consecutiveFailures = 0
        }
        state.consecutiveFailures += 1
        state.nextStartAllowedAt = now().addingTimeInterval(delaySeconds(state.consecutiveFailures))
        log(failure: "exited after \(Int(ranFor))s")
        scheduleRestartIfNeeded()
    }

    private func stop() async {
        cancelScheduledRestart()
        // The pid this call is stopping, captured before the suspension below.
        // `terminate` sleeps through its SIGTERM→SIGKILL grace, and a reconcile
        // can interleave in that window: if it re-desires the resolver it will
        // see the entry as not running and start a fresh CoreDNS, whose handle
        // this call would then discard along with its config directory — leaving
        // an unsupervised process bound to every network's address that nothing
        // can ever find again.
        let stopping = state.handle?.processIdentifier ?? state.adoptedPID
        guard stopping != nil else { return }
        let stoppingChildID = state.childID
        if let stoppingChildID { self.stoppingChildID = stoppingChildID }
        defer {
            if self.stoppingChildID == stoppingChildID { self.stoppingChildID = nil }
        }
        if let handle = state.handle {
            await handle.terminate()
        } else if let pid = state.adoptedPID, host.isAlive(pid: pid, root: root) {
            await host.terminate(pid: pid, root: root)
        }
        let current = state.handle?.processIdentifier ?? state.adoptedPID
        guard current == stopping else { return }
        state = ResolverState()
        host.removeConfiguration(root: root)
        logger.info("Stopped the host resolver")
    }

    // MARK: - Restart scheduling

    /// Own exactly one wakeup for the current backoff deadline.
    private func scheduleRestart(at deadline: Date) {
        guard !shutDown else { return }
        if scheduledRestart?.deadline == deadline { return }
        cancelScheduledRestart()
        let cancel = restartScheduler.schedule(at: deadline) { [weak self] in
            await self?.restartIfNeeded(at: deadline)
        }
        scheduledRestart = (deadline, cancel)
    }

    /// Start another backoff timer only while current desired and observed
    /// state still call for a resolver. This is used directly by exit callbacks,
    /// so crash-loop retries do not depend on another desired-state sync.
    private func scheduleRestartIfNeeded() {
        guard let deadline = state.nextStartAllowedAt,
            let desired = state.rendering,
            ResolverSupervisionPolicy.actions(
                desired: desired, observed: observedState()
            ).contains(.start)
        else { return }
        scheduleRestart(at: deadline)
    }

    /// Re-check desired and observed state when the backoff expires. Both may
    /// have changed while this task slept, so the deadline is a generation
    /// token and the supervision policy remains the authority for whether a
    /// start is still wanted.
    private func restartIfNeeded(at deadline: Date) async {
        guard !shutDown, scheduledRestart?.deadline == deadline,
            state.nextStartAllowedAt == deadline
        else { return }
        scheduledRestart = nil

        // A scheduler returning early must not bypass the backoff. The
        // production scheduler does not, but this keeps the invariant local.
        if deadline > now() {
            scheduleRestart(at: deadline)
            return
        }
        guard let desired = state.rendering,
            ResolverSupervisionPolicy.actions(
                desired: desired, observed: observedState()
            ).contains(.start)
        else { return }
        guard await applyActions(for: desired) else {
            scheduleRestartAfterFailedWrite(desired)
            return
        }
    }

    /// A configuration write can fail at the restart deadline after the child
    /// has already exited. Keep one bounded retry alive so recovery still does
    /// not depend on a control-plane mutation or full desired-state refetch.
    private func scheduleRestartAfterFailedWrite(_ desired: DesiredResolver) {
        guard
            ResolverSupervisionPolicy.actions(
                desired: desired, observed: observedState()
            ).contains(.start)
        else { return }
        let deadline = now().addingTimeInterval(
            delaySeconds(max(1, state.consecutiveFailures)))
        state.nextStartAllowedAt = deadline
        scheduleRestart(at: deadline)
    }

    private func cancelScheduledRestart() {
        scheduledRestart?.cancel()
        scheduledRestart = nil
    }

    // MARK: - Restart adoption

    /// Rebuilds state from disk on the first pass after an agent restart.
    ///
    /// A CoreDNS started by a previous agent process is still serving every
    /// network on this host, and killing it to start an identical one would cost
    /// all of them their resolver for the length of a process start — for
    /// nothing. So a recorded pid that is still alive is *adopted*: left
    /// running, and its configuration rewritten in place if desired state moved.
    ///
    /// Adoption is deliberately weak. The agent cannot re-parent a process it
    /// did not fork, so it holds no handle for an adopted child and cannot
    /// observe its exit; what it records instead is "something is serving",
    /// which the next reconcile re-checks.
    ///
    /// Returns whether it runs an outdated program. Does nothing after the first
    /// time.
    private func adoptFromDisk() -> Bool {
        guard !adopted else { return false }
        adopted = true
        guard let candidate = host.adoptable(root: root) else { return false }
        // No digest recorded: the adopted process's configuration is whatever
        // the previous agent wrote, and the first reconcile should rewrite it
        // rather than assume it still matches desired state. The rewrite costs
        // no restart — the Corefile's `reload` and the `file` plugin's watch are
        // what the adopted process picks it up with.
        state = ResolverState(handle: nil, adoptedPID: candidate.pid, configurationDigest: nil)
        logger.info(
            "Adopted a running host resolver", metadata: ["pid": .stringConvertible(candidate.pid)])
        return candidate.isOutdated
    }

    // MARK: - Helpers

    private nonisolated func delaySeconds(_ failures: Int) -> TimeInterval {
        let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: failures)
        return TimeInterval(delay.components.seconds)
    }

    private func log(failure: String) {
        let metadata: Logger.Metadata = [
            "failures": .stringConvertible(state.consecutiveFailures),
            "detail": .string(failure),
        ]
        // Below the threshold this is what a restart during a zone edit looks
        // like; above it, something is wrong that a retry will not fix — and it
        // is every network on this host, not one.
        if ResolverSupervisionPolicy.isCrashLooping(consecutiveFailures: state.consecutiveFailures) {
            logger.error("The host resolver is crash-looping", metadata: metadata)
        } else {
            logger.warning("The host resolver exited; will restart", metadata: metadata)
        }
    }
}
