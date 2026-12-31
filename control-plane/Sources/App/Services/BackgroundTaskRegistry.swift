import Fluent
import NIOConcurrencyHelpers
import Vapor

/// Tracks fire-and-forget background work (async VM-operation completion,
/// desired-state dispatch) so shutdown can wait for in-flight tasks instead of
/// tearing the database out from under them.
///
/// Async VM endpoints return 202 and continue in detached tasks that use
/// `app.db`. If the application shuts down while one is mid-flight, the task
/// can touch Fluent after its pools closed, lazily creating a connection pool
/// that nothing ever shuts down (an assertion failure in debug builds, a
/// leaked connection in release). Registering the work here lets
/// `BackgroundTaskLifecycle` drain it — bounded by a timeout — before Fluent
/// tears down.
final class BackgroundTaskRegistry: Sendable {
    private struct State {
        var tasks: [UUID: Task<Void, Never>] = [:]
        /// Those of `tasks` that end only when they are cancelled.
        var watches: Set<UUID> = []
        var isDraining = false
        /// Set once shutdown cancels what is left. Later tasks start cancelled.
        var isCancelling = false
    }

    private let state = NIOLockedValueBox(State())

    /// Start `operation` as a tracked background task. The entry removes
    /// itself on completion; insertion holds the lock while the task is
    /// created, so the removal (which needs the same lock) cannot lose the
    /// race against it.
    @discardableResult
    func spawn(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        state.withLockedValue { track(operation, in: &$0).task }
    }

    private func track(
        _ operation: @escaping @Sendable () async -> Void, in state: inout State
    ) -> (id: UUID, task: Task<Void, Never>) {
        let id = UUID()
        let task = Task {
            // Waits for the caller to let go of the lock, and with that for the
            // cancellation below: the operation must see it from the start.
            self.state.withLockedValue { _ in }
            await operation()
            self.state.withLockedValue {
                $0.tasks[id] = nil
                $0.watches.remove(id)
            }
        }
        state.tasks[id] = task
        if state.isCancelling { task.cancel() }
        return (id, task)
    }

    /// Start `operation` as a tracked task that goes on until it is cancelled,
    /// by the returned closure or by shutdown. There is no result to wait for,
    /// so shutdown cancels it first instead of giving it time to finish.
    func watch(_ operation: @escaping @Sendable () async -> Void) -> @Sendable () -> Void {
        let task = state.withLockedValue { state in
            let (id, task) = track(operation, in: &state)
            if state.isDraining { task.cancel() } else { state.watches.insert(id) }
            return task
        }
        return { task.cancel() }
    }

    /// Wait for tracked tasks to finish, giving up after `timeout` (a task
    /// stuck on a multi-minute agent-response budget must not stall
    /// shutdown). Tasks that outlive the timeout are cancelled and given
    /// `cancellationGrace` to unwind, so a long agent-response wait gets cut
    /// short instead of touching the database after Fluent tears down.
    ///
    /// Cancellation is cooperative, and plain Fluent awaits (`.find`, `.save`,
    /// `completeIfPending`) do *not* throw on cancellation — so a task parked
    /// in a slow query on an overloaded host can survive `cancel` +
    /// `cancellationGrace` and resume after storage is gone, where the next
    /// `app.db` read force-unwraps nil (`Fluent/FluentProvider.swift`). The
    /// completion paths defend against that by reading the database through
    /// ``Application/liveDB`` and re-checking `Task.isCancelled` before each
    /// access, so a drained task returns cleanly instead of crashing.
    ///
    /// The defaults give a replica with hundreds of agents time to mark each of
    /// them offline, and stay well inside the 60 seconds that the Compose and
    /// Helm deployments allow for a stop.
    ///
    /// Polls rather than awaiting task handles so a hung task cannot pin the
    /// drain past its deadline.
    func drain(
        timeout: Duration = .seconds(10),
        cancellationGrace: Duration = .seconds(5)
    ) async {
        state.withLockedValue { state in
            state.isDraining = true
            for id in state.watches { state.tasks[id]?.cancel() }
        }
        if await pollUntilEmpty(for: timeout) { return }
        let left = state.withLockedValue { state in
            state.isCancelling = true
            return Array(state.tasks.values)
        }
        for task in left { task.cancel() }
        _ = await pollUntilEmpty(for: cancellationGrace)
    }

    private func pollUntilEmpty(for timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if state.withLockedValue({ $0.tasks.isEmpty }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state.withLockedValue { $0.tasks.isEmpty }
    }
}

extension Application {
    private struct BackgroundTaskRegistryKey: StorageKey {
        typealias Value = BackgroundTaskRegistry
    }

    /// The registry is created in `configure()` before any route can spawn
    /// work; the assertion guards against storage-ordering regressions.
    var backgroundTasks: BackgroundTaskRegistry {
        guard let registry = backgroundTasksIfConfigured else {
            fatalError("BackgroundTaskRegistry not configured. Configure it in configure().")
        }
        return registry
    }

    var backgroundTasksIfConfigured: BackgroundTaskRegistry? { storage[BackgroundTaskRegistryKey.self] }

    func setUpBackgroundTaskRegistry() {
        // Fluent closes the databases in a lifecycle handler of its own, which it
        // adds when it is first used. Handlers stop in reverse order, so that one
        // has to be there already, or the drain would run without a database.
        _ = databases
        setStorageValue(BackgroundTaskRegistryKey.self, to: BackgroundTaskRegistry())
        lifecycle.use(BackgroundTaskLifecycle())
    }

    /// Fluent's default database, or `nil` when the current background task has
    /// been cancelled by shutdown's drain.
    ///
    /// After `BackgroundTaskLifecycle` cancels a task that outlived the drain,
    /// Vapor clears application storage, and any later read of `app.db`
    /// force-unwraps nil (`Fluent/FluentProvider.swift`), crashing the whole
    /// process. Post-`202` completion paths capture this once before their
    /// first database access and reuse the handle: a `nil` here means
    /// "cancelled — bail", and a task already parked in a
    /// non-cancellation-throwing Fluent await resolves to a harmless thrown
    /// error on the captured handle rather than a fatal unwrap.
    ///
    /// The check is sound because `Task.isCancelled` can be true here only
    /// because `drain` issued the cancel, and `drain` issues it *before* it
    /// returns — so before Vapor clears storage. A non-nil return therefore
    /// guarantees storage is still live.
    var liveDB: (any Database)? {
        Task.isCancelled ? nil : self.db
    }
}

/// Drains tracked background work during shutdown. Runs just before Fluent
/// closes its connection pools (see `setUpBackgroundTaskRegistry`), so in-flight
/// tasks get to finish their database writes while the pools are still alive.
struct BackgroundTaskLifecycle: LifecycleHandler {
    func shutdownAsync(_ application: Application) async {
        await application.backgroundTasks.drain()
    }
}
