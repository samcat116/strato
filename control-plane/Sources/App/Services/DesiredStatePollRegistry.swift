import Foundation
import Vapor

/// The parked desired-state long-polls this replica is holding (ADR 0001
/// stage 10).
///
/// This is what replaces the `agent:{name}:replica` routing directory for
/// desired state. A mutation no longer has to discover *which* replica can
/// reach an agent: it rings a contentless broadcast doorbell, every replica
/// asks its own registry whether it happens to hold that agent's poll, at most
/// one does, and the rest no-op. The registry is deliberately in-memory and
/// process-local — it describes sockets this process is holding open, which is
/// not information any other process can use or needs to durably know.
///
/// Losing a wake-up is safe by construction. A parked poll always has a
/// deadline, so the worst case for a dropped doorbell is that the poll returns
/// `304` at its hold window and the agent immediately re-polls; and the agent's
/// unconditional periodic re-fetch sits behind that as the correctness
/// invariant. Over-ringing is free.
actor DesiredStatePollRegistry {
    /// Per agent key, the continuations of every poll parked here. Normally at
    /// most one, but a re-poll racing its predecessor's teardown (long-poll
    /// timeout fires while the old request is still registered, or a
    /// load balancer re-routes on reconnect) legitimately produces two for a
    /// moment, so this is a collection rather than a single slot.
    private var waiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// Parks polls whose answer depends on the whole fleet, not on one agent.
    /// Not a legal agent key, so it cannot collide with one.
    private static let anyAgentKey = CoordinationService.doorbellAllAgents

    /// Rings heard so far. Read before assembling and passed to
    /// `waitForAnyRing`, it closes the gap between reading state and parking.
    private(set) var ringCount: UInt64 = 0

    /// Deliveries of rings so far. Read before assembling and passed to
    /// `wait(agentKey:until:after:)`, it closes the same gap for one agent.
    ///
    /// Counts deliveries and not rings, because a ring that is still held back
    /// by `coalesceWindow` wakes the poll that parks in the meantime anyway.
    /// Counting it here too would spend one assembly per ring on a burst.
    private(set) var deliveryCount: UInt64 = 0

    /// The delivery that last concerned each agent alone, and all of them.
    private var lastDelivery: [String: UInt64] = [:]
    private var lastDeliveryToAll: UInt64 = 0

    /// Rings waiting to be delivered, and the task that will deliver them.
    /// See `coalesceWindow`.
    private var pendingKeys: Set<String> = []
    private var pendingAll = false
    private var flushTask: Task<Void, Never>?

    /// How long a ring is held so that rings arriving behind it collapse into
    /// the same wake-up.
    ///
    /// Without this, a burst of mutations costs one full assembly per ring per
    /// parked poll: the woken poll re-assembles, finds the same digest, parks
    /// again, and is woken by the next ring. A script adding twenty
    /// security-group rules would otherwise burn twenty assemblies of a network
    /// controller's state, which covers its whole site.
    ///
    /// The cost is up to this much added doorbell latency, which is nothing
    /// against the reconcile that follows (a VM create is seconds of work
    /// agent-side). Correctness does not depend on it either way: a woken poll
    /// re-reads current state from Postgres, so collapsing two rings into one
    /// wake-up loses nothing — the single assembly sees both mutations.
    static let coalesceWindow: Duration = .milliseconds(50)

    /// Ceiling on polls parked simultaneously for one agent.
    ///
    /// A healthy agent has exactly one. Two is legitimate and transient — a
    /// re-poll racing its predecessor's teardown, or a load balancer re-routing
    /// on reconnect — which is why the cap is not one and why `waiters` holds a
    /// collection per key. Past it, a misbehaving or looping agent would
    /// otherwise be able to park unbounded polls, each doing a full assembly on
    /// every doorbell; the endpoint is deliberately exempt from rate limiting
    /// (`RateLimitMiddleware`, where one shared sidecar IP would bucket the
    /// whole fleet together), so this is what bounds that amplification.
    static let maxParkedPollsPerAgent = 3

    /// Whether a `wait` actually parked. `refused` means the per-agent cap was
    /// already reached — the caller must idle rather than answer immediately,
    /// or the excess polls turn into a hot loop.
    ///
    /// `stopping` means the replica is about to close its database: answer now
    /// and without it. The agent's next poll goes to a replica that stays.
    enum ParkOutcome: Sendable, Equatable {
        case parked
        case refused
        case stopping
    }

    /// Requests that wait without listening for a doorbell (`idle(until:)`).
    /// Not a legal agent key either.
    private static let idleKey = "idle"

    private(set) var isStopping = false

    /// Ends every wait, and every new one at once, so that shutdown doesn't have
    /// to sit out the hold window of each parked poll.
    func stop() {
        isStopping = true
        wake(waiters)
        waiters.removeAll()
    }

    /// Waits until `deadline` whatever rings, or until `stop()`.
    func idle(until deadline: ContinuousClock.Instant) async {
        while !isStopping, !Task.isCancelled, ContinuousClock.now < deadline {
            _ = await wait(agentKey: Self.idleKey, until: deadline, limit: .max)
        }
    }

    /// Park until the doorbell rings for `agentKey`, `deadline` passes, or the
    /// calling request is cancelled (client hung up). Never throws: every
    /// outcome is "go re-assemble and decide", and the caller distinguishes
    /// them by re-checking the clock.
    ///
    /// Returns at once if a ring for this agent was delivered since
    /// `deliveryCount` was `count`. Such a ring found no parked poll to wake,
    /// and the state that the caller has assembled may predate it.
    @discardableResult
    func wait(
        agentKey: String, until deadline: ContinuousClock.Instant, after count: UInt64
    ) async -> ParkOutcome {
        guard isStopping || !hasDelivery(for: agentKey, after: count) else { return .parked }
        return await wait(agentKey: agentKey, until: deadline, limit: Self.maxParkedPollsPerAgent)
    }

    /// Whether a ring that concerns the agent was delivered since
    /// `deliveryCount` was `count`.
    func hasDelivery(for agentKey: String, after count: UInt64) -> Bool {
        max(lastDelivery[agentKey] ?? 0, lastDeliveryToAll) > count
    }

    /// Park until the doorbell rings for any agent, or return at once if it has
    /// since `ringCount` was `count`. Otherwise as `wait(agentKey:until:)`.
    func waitForAnyRing(
        after count: UInt64, until deadline: ContinuousClock.Instant, limit: Int
    ) async -> ParkOutcome {
        guard isStopping || ringCount == count else { return .parked }
        return await wait(agentKey: Self.anyAgentKey, until: deadline, limit: limit)
    }

    private func wait(
        agentKey: String, until deadline: ContinuousClock.Instant, limit: Int
    ) async -> ParkOutcome {
        guard !isStopping else { return .stopping }
        guard (waiters[agentKey]?.count ?? 0) < limit else {
            return .refused
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // `onCancel` fires immediately — and therefore possibly before
                // this body runs — when the task is already cancelled on entry.
                // Registering anyway would park a request nobody is waiting on
                // until the deadline timer swept it up. Checking here closes
                // that window: this runs on the actor, so it cannot interleave
                // with `resume`.
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                waiters[agentKey, default: [:]][id] = continuation
                // The deadline lives in a detached child rather than in a
                // `race` helper so that resuming via the doorbell removes the
                // waiter immediately; the timer then finds nothing and exits.
                // Unstructured on purpose — it must outlive a cancelled parent
                // long enough to clean up its own entry.
                Task {
                    try? await Task.sleep(until: deadline, clock: ContinuousClock())
                    self.resume(agentKey: agentKey, id: id)
                }
            }
        } onCancel: {
            Task { await self.resume(agentKey: agentKey, id: id) }
        }
        return isStopping ? .stopping : .parked
    }

    private func wake(_ parked: [String: [UUID: CheckedContinuation<Void, Never>]]) {
        for continuations in parked.values {
            for continuation in continuations.values { continuation.resume() }
        }
    }

    /// Wake every poll parked for `agentKey`. Contentless: a woken poll
    /// re-assembles and decides for itself whether anything actually changed,
    /// so a spurious ring costs one assembly and never a wrong answer.
    func ring(agentKey: String) {
        ringCount += 1
        pendingKeys.insert(agentKey)
        pendingKeys.insert(Self.anyAgentKey)
        scheduleFlush()
    }

    /// Wake every poll parked here, whoever it belongs to. The fleet-wide
    /// counterpart of `ring`, for changes whose hosts can't be told apart. Each
    /// woken poll still re-assembles and decides for itself, so the ones that
    /// were not actually affected simply park again.
    func ringAll() {
        ringCount += 1
        pendingAll = true
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: Self.coalesceWindow, clock: ContinuousClock())
            self.flush()
        }
    }

    private func flush() {
        flushTask = nil
        let all = pendingAll
        let keys = pendingKeys
        pendingAll = false
        pendingKeys.removeAll()
        deliveryCount += 1

        if all {
            lastDeliveryToAll = deliveryCount
            lastDelivery.removeAll()
            wake(waiters)
            waiters.removeAll()
            return
        }
        for key in keys {
            if key != Self.anyAgentKey { lastDelivery[key] = deliveryCount }
            guard let parked = waiters.removeValue(forKey: key) else { continue }
            for continuation in parked.values {
                continuation.resume()
            }
        }
    }

    /// The agent keys with at least one parked poll. Test seam — production
    /// code never asks, because "do I hold this agent's poll?" is answered by
    /// `ring` doing nothing.
    var parkedAgentKeys: Set<String> {
        Set(waiters.filter { !$0.value.isEmpty }.keys)
    }

    /// Requests waiting now, the idling ones included. Test seam too.
    var parkedCount: Int { waiters.values.reduce(0) { $0 + $1.count } }

    private func resume(agentKey: String, id: UUID) {
        guard let continuation = waiters[agentKey]?.removeValue(forKey: id) else { return }
        if waiters[agentKey]?.isEmpty == true {
            waiters.removeValue(forKey: agentKey)
        }
        continuation.resume()
    }
}

extension Application {
    private struct DesiredStatePollRegistryKey: StorageKey, LockKey {
        typealias Value = DesiredStatePollRegistry
    }

    /// The long-polls parked on this replica. Through `lazyService` so two
    /// concurrent first accesses cannot end up holding different registries —
    /// a poll parked on one and rung on the other would sleep out its full
    /// hold window.
    var desiredStatePollRegistry: DesiredStatePollRegistry {
        lazyService(DesiredStatePollRegistryKey.self) { DesiredStatePollRegistry() }
    }
}
