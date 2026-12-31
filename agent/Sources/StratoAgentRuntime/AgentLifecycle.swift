import Dispatch
import Logging
import ServiceLifecycle
import StratoAgentCore
import Synchronization
import UnixSignals

/// Runs the agent, its background loops and its telemetry export in one
/// `ServiceGroup` (STR-543), and says what the process should exit with.
///
/// The group traps SIGTERM and SIGINT and stops its services one at a time in
/// the reverse of the order below, each only after the one before it returned:
///
/// 1. telemetry export, so that it still sends what the shutdown measured
/// 2. the agent: its startup, and on shutdown the teardown in `Agent.stop()`
/// 3. the background loops (see `AgentBackgroundLoops`)
/// 4. the watchdog, which is therefore the first to hear of any shutdown
///
/// So `systemctl stop` or Ctrl-C ends the loops, incoming work first, then
/// unregisters and closes the backends, then flushes telemetry. A shutdown that
/// the agent asks for itself, after a self-update, takes the same path.
struct AgentLifecycle: Sendable {
    /// How long after a shutdown begins the process waits before leaving
    /// anyway. Comfortably above a healthy shutdown (a second or two) and well
    /// under the unit's `TimeoutStopSec`, so a wedged stop still produces a
    /// clean exit rather than a SIGKILL.
    static let shutdownWatchdogSeconds: Double = 20

    var telemetry: (any Service)?
    var agent: any Service
    var loops: [any Service]
    /// Read by the watchdog, so it must answer without waiting for anything.
    var updateRestartPending: @Sendable () -> Bool
    /// Hands the agent the means to shut the whole group down.
    var bindShutdownTrigger: @Sendable (@escaping @Sendable () async -> Void) async -> Void = { _ in }
    var gracefulShutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    var watchdogSeconds = Self.shutdownWatchdogSeconds
    /// What the watchdog ends the process with.
    var exit: @Sendable (Int32) -> Void = { exitImmediately($0) }
    var logger: Logger

    init(
        telemetry: (any Service)?, agent: any Service, loops: [any Service],
        updateRestartPending: @escaping @Sendable () -> Bool, logger: Logger
    ) {
        self.telemetry = telemetry
        self.agent = agent
        self.loops = loops
        self.updateRestartPending = updateRestartPending
        self.logger = logger
    }

    init(agent: Agent, telemetry: AgentTelemetryExporter?, logger: Logger) {
        self.init(
            telemetry: telemetry, agent: AgentService(agent: agent), loops: agent.loops.services,
            updateRestartPending: { agent.restartAfterUpdate.withLock { $0 } }, logger: logger)
        bindShutdownTrigger = { trigger in await agent.setShutdownTrigger(trigger) }
    }

    /// A successful self-update ends with a deliberate non-zero exit so a
    /// supervisor with Restart=on-failure (what install.sh writes) starts the
    /// new binary. A plain `systemctl stop` or Ctrl-C still exits 0.
    static func exitCode(failed: Bool, updateRestartPending: Bool) -> Int32 {
        if failed { return 1 }
        return updateRestartPending ? AgentUpdater.restartExitCode : 0
    }

    /// Runs until the group has shut down.
    ///
    /// - Returns: The code to exit with. A shutdown that gets stuck does not
    ///   return: the watchdog calls `exit` with the same code instead.
    func run() async -> Int32 {
        let failed = Flag()
        let exitCode: @Sendable () -> Int32 = { [updateRestartPending] in
            Self.exitCode(failed: failed.isSet, updateRestartPending: updateRestartPending())
        }
        let watchdog = ShutdownWatchdog(seconds: watchdogSeconds, logger: logger, exitCode: exitCode, exit: exit)

        var services: [ServiceGroupConfiguration.ServiceConfiguration] = []
        if let telemetry { services.append(.init(service: telemetry)) }
        // However the agent ends, everything else goes with it.
        services.append(
            .init(
                service: agent, successTerminationBehavior: .gracefullyShutdownGroup,
                failureTerminationBehavior: .gracefullyShutdownGroup))
        services += loops.map { .init(service: $0) }
        services.append(.init(service: watchdog))
        let group = ServiceGroup(
            configuration: .init(
                services: services, gracefulShutdownSignals: gracefulShutdownSignals, logger: logger))
        await bindShutdownTrigger { await group.triggerGracefulShutdown() }

        do {
            try await group.run()
        } catch {
            failed.set()
            logger.error("Agent failed: \(error)")
            if case AgentError.registrationRejected = error {
                logger.error(
                    "The control plane rejected this agent's identity. Verify the SPIRE registration entry for this agent's SPIFFE ID and that the control plane trusts the same trust domain."
                )
            }
        }
        watchdog.disarm()
        return exitCode()
    }
}

/// The agent itself as a service: its startup, and on graceful shutdown the
/// ordered teardown in `Agent.stop()`.
struct AgentService: Service, CustomStringConvertible {
    let agent: Agent

    var description: String { "agent" }

    func run() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Returns only once a stop() has finished, and throws when the
            // agent fails. A failure ends it as it always has, without a
            // teardown, except that it doesn't leave DNS on its own forever.
            group.addTask {
                do {
                    try await agent.start()
                } catch {
                    // systemd starts the agent again, but it may fail each time.
                    var rejected = false
                    if case AgentError.registrationRejected = error { rejected = true }
                    await agent.handOverResolver(afterRejection: rejected)
                    throw error
                }
            }
            group.addTask {
                // Thrown on cancellation, which is how this ends after a failure.
                do { try await gracefulShutdown() } catch { return }
                await agent.stop()
            }
            // When the stop is the first to end, it interrupted the startup,
            // and cancelling that keeps it from sitting out a retry delay.
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

/// One of the agent's background loops as a service.
///
/// The agent starts work on it with ``start(_:)``. The group ends that work at
/// this loop's place in the shutdown order.
final class AgentLoopService: Service, CustomStringConvertible {
    /// How long a stopping loop is waited for. A loop that is in the middle of
    /// a slow probe or a registration is left behind after this: the process is
    /// exiting, and the agent keeps its state-directory lock until then.
    static let stopBudgetSeconds = 1

    private struct State {
        var tasks: [UInt64: Task<Void, Never>] = [:]
        var nextID: UInt64 = 0
        var stopped = false
    }

    let name: String
    private let logger: Logger
    private let state = Mutex(State())

    var description: String { name }

    init(_ name: String, logger: Logger) {
        self.name = name
        self.logger = logger
    }

    /// Runs `body` until it returns or this loop is stopped.
    ///
    /// - Returns: False when the loop has been stopped, and `body` will not run.
    @discardableResult
    func start(_ body: @escaping @Sendable () async -> Void) -> Bool {
        state.withLock { state in
            guard !state.stopped else { return false }
            let id = state.nextID
            state.nextID += 1
            state.tasks[id] = Task { [weak self] in
                await body()
                self?.state.withLock { $0.tasks[id] = nil }
            }
            return true
        }
    }

    func run() async {
        // Stays for the agent's lifetime even when nothing was started: the
        // group treats a service that returns during another's shutdown as a
        // failure. Cancellation ends the wait too, and means the same here.
        try? await gracefulShutdown()
        await stop()
    }

    /// Cancels what is running and waits ``stopBudgetSeconds`` for it.
    func stop() async {
        let tasks = state.withLock { state -> [Task<Void, Never>] in
            state.stopped = true
            defer { state.tasks.removeAll() }
            return Array(state.tasks.values)
        }
        guard !tasks.isEmpty else { return }
        for task in tasks { task.cancel() }
        do {
            try await StageBudget.run(
                seconds: Self.stopBudgetSeconds, stage: "stop \(name)", onTimeout: .abandon
            ) {
                for task in tasks { await task.value }
            }
        } catch {
            logger.warning(
                "Background loop did not stop within its budget; leaving it behind",
                metadata: ["loop": .string(name)])
        }
    }
}

/// The agent's background loops.
///
/// To add one, add it here and to ``services``: that gives it a place in the
/// shutdown order, and `Agent.stop()` needs no change.
struct AgentBackgroundLoops: Sendable {
    /// Drains frames from the control plane onto the per-resource queue.
    let inboundMessages: AgentLoopService
    /// Send sandbox exec events and workload log lines to the control plane.
    let sandboxPumps: AgentLoopService
    /// Turn pushed hypervisor transitions into observed-state reports.
    let lifecyclePumps: AgentLoopService
    /// Reconnects to the control plane after a lost connection.
    let controlPlaneReconnect: AgentLoopService
    /// Retries a network service that failed to connect.
    let networkReconnect: AgentLoopService
    let dependencyObservation: AgentLoopService
    /// Tells the control plane at once when a host of a BGP site loses its routers.
    let upstreamWatch: AgentLoopService
    let resourceTelemetry: AgentLoopService
    /// Compares this host's setup with the agent's list of host software.
    let hostSetup: AgentLoopService

    init(logger: Logger) {
        inboundMessages = AgentLoopService("inbound-messages", logger: logger)
        sandboxPumps = AgentLoopService("sandbox-pumps", logger: logger)
        lifecyclePumps = AgentLoopService("lifecycle-pumps", logger: logger)
        controlPlaneReconnect = AgentLoopService("control-plane-reconnect", logger: logger)
        networkReconnect = AgentLoopService("network-reconnect", logger: logger)
        dependencyObservation = AgentLoopService("dependency-observation", logger: logger)
        upstreamWatch = AgentLoopService("upstream-watch", logger: logger)
        resourceTelemetry = AgentLoopService("resource-telemetry", logger: logger)
        hostSetup = AgentLoopService("host-setup", logger: logger)
    }

    /// In the order the group starts them. It stops them in reverse, so
    /// incoming work stops first.
    var services: [AgentLoopService] {
        [
            resourceTelemetry, hostSetup, dependencyObservation, upstreamWatch, networkReconnect,
            controlPlaneReconnect, lifecyclePumps, sandboxPumps, inboundMessages,
        ]
    }

    /// Stops them in that order, for an agent that no group runs.
    func stopAll() async {
        for loop in services.reversed() { await loop.stop() }
    }
}

/// Ends the process when a shutdown has not done so in time.
///
/// Whatever the shutdown would still be waiting on, waiting longer does not
/// help: a stop that has not finished in this long is wedged, and the workloads
/// that matter (QEMU, Firecracker) are separate processes that outlive the
/// agent by design.
///
/// Deliberately a Dispatch timer, not `Task.sleep`: the failure this guards
/// against includes the concurrency runtime itself failing to wind the process
/// down, and a watchdog that runs on the pool it is watching is no watchdog at
/// all. The group's own time limits don't replace it for the same reason, and
/// because going over them cancels the teardown or is a `fatalError`.
final class ShutdownWatchdog: Service, CustomStringConvertible {
    private let seconds: Double
    private let logger: Logger
    private let exitCode: @Sendable () -> Int32
    private let exit: @Sendable (Int32) -> Void
    private let disarmed = Flag()

    var description: String { "shutdown-watchdog" }

    init(
        seconds: Double, logger: Logger, exitCode: @escaping @Sendable () -> Int32,
        exit: @escaping @Sendable (Int32) -> Void
    ) {
        self.seconds = seconds
        self.logger = logger
        self.exitCode = exitCode
        self.exit = exit
    }

    func run() async {
        // Last in the group, so the first that it stops, whatever began the
        // shutdown: a signal, the agent after a self-update, or a failure.
        // Cancellation ends the wait too, and is as much a shutdown.
        try? await gracefulShutdown()
        logger.info("Shutting down gracefully")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
            guard !disarmed.isSet else { return }
            logger.error("Shutdown did not reach process exit within \(Int(seconds))s; exiting now")
            exit(exitCode())
        }
    }

    /// For a shutdown that finished. Only a test outlives one.
    func disarm() {
        disarmed.set()
    }
}

private final class Flag: Sendable {
    private let value = Mutex(false)

    var isSet: Bool { value.withLock { $0 } }

    func set() {
        value.withLock { $0 = true }
    }
}
