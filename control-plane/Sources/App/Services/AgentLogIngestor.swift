import Foundation
import Synchronization
import StratoShared
import Vapor

/// A log line an agent reports on behalf of one of the resources it hosts,
/// admissible only once the reporting agent is confirmed to own that resource.
protocol AgentLoggedResourceMessage: Sendable {
    /// Resource kind as it reads in the drop warning ("sandbox", "VM").
    static var resourceKind: String { get }
    /// The resource whose ownership is checked before the line is pushed.
    var owningResourceID: String { get }
    var retainedLogBytes: Int { get }
}

extension SandboxLogMessage: AgentLoggedResourceMessage {
    static var resourceKind: String { "sandbox" }
    var owningResourceID: String { sandboxID }
    var retainedLogBytes: Int { requestID.utf8.count + sandboxID.utf8.count + stream.utf8.count + message.utf8.count }
}

extension VMLogMessage: AgentLoggedResourceMessage {
    static var resourceKind: String { "vm" }
    var owningResourceID: String { vmID }
    var retainedLogBytes: Int {
        requestID.utf8.count + vmID.utf8.count + message.utf8.count + (hasOperation ? operation.utf8.count : 0)
    }
}

/// Both resource ingestors share one outage log budget for the replica.
private enum WorkloadLogOutageReporter {
    private static let nextReport = Mutex<ContinuousClock.Instant?>(nil)

    static func report(_ error: any Error, logger: Logger) {
        let report = nextReport.withLock { next in
            let now = ContinuousClock.now
            if let next, next > now { return false }
            next = now.advanced(by: .seconds(30))
            return true
        }
        if report { logger.error("Loki workload log delivery failed; shedding until next probe: \(error)") }
    }
}

/// The resource a log line names and the agent that sent it, which has to own
/// that resource.
struct AgentLogSource: Hashable, Sendable {
    let resourceID: String
    let agentKey: String
}

/// Ownership answers, for at most `capacity` sources.
///
/// A full cache gives up one entry for each new one, never the whole working
/// set. The victim is an expired entry if a few probes find one, and a random
/// one otherwise. Evicting the oldest would miss every time when slightly more
/// sources than fit take turns, which is how busy hosts log.
struct LogOwnershipCache: Sendable {
    static let capacity = 1024
    private static let expiryProbes = 16

    private struct Answer: Sendable {
        let owned: Bool
        let expiresAt: Date
        let slot: Int
    }

    private var answers: [AgentLogSource: Answer] = [:]
    /// The cached sources, so that picking a victim doesn't walk the dictionary.
    private var slots: [AgentLogSource] = []
    private var probe = 0

    var count: Int { answers.count }

    /// Nil when there is no answer, or only an expired one.
    func owned(_ source: AgentLogSource, now: Date) -> Bool? {
        guard let answer = answers[source], answer.expiresAt > now else { return nil }
        return answer.owned
    }

    mutating func store(_ owned: Bool, for source: AgentLogSource, now: Date, expiresAt: Date) {
        let slot: Int
        if let known = answers[source] {
            slot = known.slot
        } else if slots.count < Self.capacity {
            slot = slots.count
            slots.append(source)
        } else {
            slot = victim(now: now)
            answers[slots[slot]] = nil
            slots[slot] = source
        }
        answers[source] = Answer(owned: owned, expiresAt: expiresAt, slot: slot)
    }

    private mutating func victim(now: Date) -> Int {
        for _ in 0..<Self.expiryProbes {
            probe = (probe + 1) % slots.count
            if let answer = answers[slots[probe]], answer.expiresAt <= now { return probe }
        }
        return Int.random(in: slots.indices)
    }
}

/// Lossy, bounded telemetry. One worker checks uncached ownership and pushes
/// batches in FIFO order; neither database nor Loki latency blocks the socket.
final class AgentLogIngestor<Message: AgentLoggedResourceMessage>: Sendable {
    /// The sources whose agent owns the resource, out of distinct ones from a
    /// single batch. Throws when that can't be told, which isn't an answer.
    typealias OwnershipCheck = @Sendable (_ sources: [AgentLogSource]) async throws -> Set<AgentLogSource>
    typealias Push = @Sendable (_ messages: [Message]) async throws -> Void
    static var ownershipTTL: TimeInterval { 30 }

    struct Entry: Sendable {
        let message: Message
        let agentKey: String

        var source: AgentLogSource { AgentLogSource(resourceID: message.owningResourceID, agentKey: agentKey) }
    }

    private struct State: Sendable {
        var cache = LogOwnershipCache()
        var retryAt: Date?
    }

    private final class StateBox: Sendable {
        let value = Mutex(State())
    }

    private let state: StateBox
    private let queue: BoundedLogQueue<Entry>
    private let worker: Task<Void, Never>
    private let now: @Sendable () -> Date

    init(
        logger: Logger,
        now: @escaping @Sendable () -> Date = Date.init,
        bufferLimitBytes: Int = BoundedLogQueue<Entry>.defaultByteLimit,
        batchInterval: Duration = .milliseconds(100),
        outageInterval: TimeInterval = 30,
        checkOwnership: @escaping OwnershipCheck,
        push: @escaping Push
    ) {
        precondition(outageInterval > 0 && batchInterval >= .zero)
        self.now = now
        let state = StateBox()
        self.state = state
        let queue = BoundedLogQueue<Entry>(byteLimit: bufferLimitBytes) { snapshot, dropped, reason in
            Telemetry.recordWorkloadLogQueue(kind: Message.resourceKind, count: snapshot.count, bytes: snapshot.bytes)
            if dropped > 0 {
                Telemetry.workloadLogsDropped(kind: Message.resourceKind, reason: reason.rawValue, count: dropped)
            }
        }
        self.queue = queue
        // Capture dependencies, never the owner: shutdown/deinit cancels even
        // while the worker is awaiting a slow ownership check or Loki request.
        self.worker = Task {
            for await _ in queue.notifications {
                // Flush on size pressure, otherwise within the coalescing
                // window. Polling this bounded snapshot uses no per-line tasks.
                let deadline = ContinuousClock.now.advanced(by: batchInterval)
                do {
                    while ContinuousClock.now < deadline {
                        let pending = queue.snapshot
                        if pending.count >= 256 || pending.bytes >= 256 * 1024 { break }
                        try await Task.sleep(for: min(.milliseconds(5), ContinuousClock.now.duration(to: deadline)))
                    }
                } catch { break }
                guard !Task.isCancelled else { break }
                if state.value.withLock({ $0.retryAt.map { $0 > now() } ?? false }) {
                    queue.discard(reason: .backendUnavailable)
                    continue
                }
                let entries = queue.drain()
                var messages: [Message] = []
                var rejected = 0
                var accounted = false
                defer {
                    if !accounted, Task.isCancelled, entries.count > rejected {
                        Telemetry.workloadLogsDropped(
                            kind: Message.resourceKind, reason: "shutdown", count: entries.count - rejected)
                    }
                }
                let ownership = await Self.resolveOwnership(
                    of: entries.map(\.source), state: state, now: now, check: checkOwnership)
                guard !Task.isCancelled else { return }
                var unchecked = 0
                for entry in entries {
                    switch ownership[entry.source] {
                    case true?: messages.append(entry.message)
                    case false?: rejected += 1
                    case nil: unchecked += 1
                    }
                }
                if rejected > 0 {
                    Telemetry.workloadLogsDropped(kind: Message.resourceKind, reason: "unowned", count: rejected)
                }
                if unchecked > 0 {
                    Telemetry.workloadLogsDropped(
                        kind: Message.resourceKind, reason: "ownership_check_failed", count: unchecked)
                    rejected += unchecked
                }
                guard !Task.isCancelled, !messages.isEmpty else { continue }
                let started = ContinuousClock.now
                do {
                    try await push(messages)
                    state.value.withLock { $0.retryAt = nil }
                } catch {
                    if Task.isCancelled { return }
                    state.value.withLock { $0.retryAt = now().addingTimeInterval(outageInterval) }
                    Telemetry.workloadLogPushFailed(kind: Message.resourceKind)
                    Telemetry.workloadLogsDropped(
                        kind: Message.resourceKind, reason: "push_failed", count: messages.count)
                    queue.discard(reason: .backendUnavailable)
                    WorkloadLogOutageReporter.report(error, logger: logger)
                }
                accounted = true
                Telemetry.workloadLogBatchCompleted(kind: Message.resourceKind, elapsed: started.duration(to: .now))
            }
        }
    }

    deinit {
        queue.finish()
        worker.cancel()
    }

    /// Who owns what in one batch, with a single check for everything that the
    /// cache can't answer. A source is missing when its check failed: nothing
    /// is known about it then, so its next line asks again.
    private static func resolveOwnership(
        of sources: [AgentLogSource], state: StateBox, now: @Sendable () -> Date, check: OwnershipCheck
    ) async -> [AgentLogSource: Bool] {
        var checked: [AgentLogSource: Bool] = [:]
        var failed = false
        while true {
            // Cached answers are read again after each check, also a failed one,
            // since they can expire while it waits for the database.
            var resolved = checked
            var misses: [AgentLogSource] = []
            var seen: Set<AgentLogSource> = []
            state.value.withLock { state in
                let now = now()
                for source in sources where checked[source] == nil && seen.insert(source).inserted {
                    if let owned = state.cache.owned(source, now: now) {
                        resolved[source] = owned
                    } else {
                        misses.append(source)
                    }
                }
            }
            guard !misses.isEmpty, !failed, !Task.isCancelled else { return resolved }
            guard let owned = try? await check(misses) else {
                failed = true
                continue
            }
            state.value.withLock { state in
                let now = now()
                for source in misses {
                    checked[source] = owned.contains(source)
                    state.cache.store(
                        owned.contains(source), for: source, now: now, expiresAt: now.addingTimeInterval(ownershipTTL))
                }
            }
        }
    }

    var isCircuitOpen: Bool { state.value.withLock { $0.retryAt.map { $0 > now() } ?? false } }

    var queueSnapshot: BoundedLogQueue<Entry>.Snapshot { queue.snapshot }

    /// Cached negative ownership and open-circuit lines never occupy queue
    /// space. Cache misses stay in the bounded FIFO for the single worker.
    func enqueue(_ message: Message, fromAgentKey agentKey: String) {
        // Resource IDs are UUIDs and authenticated agent identities are short.
        // Bound retained cache keys too, including negative ownership answers.
        guard message.owningResourceID.utf8.count <= 256, agentKey.utf8.count <= 1024 else {
            Telemetry.workloadLogsDropped(kind: Message.resourceKind, reason: "unowned", count: 1)
            return
        }
        let reason: String? = state.value.withLock { state in
            if let retryAt = state.retryAt, retryAt > now() { return "backend_unavailable" }
            let source = AgentLogSource(resourceID: message.owningResourceID, agentKey: agentKey)
            return state.cache.owned(source, now: now()) == false ? "unowned" : nil
        }
        if let reason {
            Telemetry.workloadLogsDropped(kind: Message.resourceKind, reason: reason, count: 1)
            return
        }
        queue.append(
            Entry(message: message, agentKey: agentKey), byteCount: message.retainedLogBytes + agentKey.utf8.count)
    }

    /// Pending telemetry is lossy at shutdown; cancel the active operation and
    /// release queued messages immediately rather than waiting on Loki.
    func shutdown() {
        queue.finish()
        worker.cancel()
    }
}

typealias SandboxLogIngestor = AgentLogIngestor<SandboxLogMessage>
typealias VMLogIngestor = AgentLogIngestor<VMLogMessage>

// MARK: - Application Extension

extension Application {
    private struct SandboxLogIngestorKey: StorageKey, LockKey {
        typealias Value = SandboxLogIngestor
    }

    private struct VMLogIngestorKey: StorageKey, LockKey {
        typealias Value = VMLogIngestor
    }

    func shutdownWorkloadLogIngestors() {
        storage[SandboxLogIngestorKey.self]?.shutdown()
        storage[VMLogIngestorKey.self]?.shutdown()
        sandboxExecLogIngestorIfCreated?.shutdown()
    }

    var sandboxLogIngestor: SandboxLogIngestor {
        get {
            lazyService(SandboxLogIngestorKey.self) {
                // Capture the services, not the Application, so the ingestor
                // does not retain the app that stores it.
                let agentService = self.agentService
                let lokiService = self.lokiService
                return SandboxLogIngestor(
                    logger: logger,
                    checkOwnership: { try await agentService.sandboxesOwnedByAgents($0) },
                    push: { message in
                        try await lokiService.pushSandboxLogs(message)
                    }
                )
            }
        }
    }

    var vmLogIngestor: VMLogIngestor {
        get {
            lazyService(VMLogIngestorKey.self) {
                let agentService = self.agentService
                let lokiService = self.lokiService
                return VMLogIngestor(
                    logger: logger,
                    checkOwnership: { try await agentService.vmsOwnedByAgents($0) },
                    push: { message in
                        try await lokiService.pushLogs(message)
                    }
                )
            }
        }
    }
}

struct WorkloadLogIngestorLifecycle: LifecycleHandler {
    func shutdownAsync(_ application: Application) async {
        application.shutdownWorkloadLogIngestors()
    }
}
