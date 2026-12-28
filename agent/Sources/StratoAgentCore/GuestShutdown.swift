/// A guest that ends when its host process does, and so has to be stopped
/// first.
@MainActor
public protocol StoppableGuest: Sendable {
    /// Whether the guest no longer runs, for whatever reason.
    var isStopped: Bool { get }
    var isPaused: Bool { get }
    /// Whether the guest can take a request to stop now. It can't while it
    /// starts, pauses or resumes.
    var canRequestStop: Bool { get }
    /// Whether the guest can be forced to stop now.
    var canStop: Bool { get }
    func resume() async throws
    /// Asks the guest to stop, as the power button does.
    func requestStop() throws
    /// Forces the guest to stop. It loses what it hasn't written to disk.
    func stop() async throws
}

/// Stops all guests of a process that is about to exit.
public enum GuestShutdown {
    public enum Failure: Error, Equatable {
        /// The guest was in transition until the end, so nothing could stop it.
        case neverStoppable
    }

    /// Asks every guest to stop at the same time, gives them one shared grace
    /// period, and forces those that still run after it.
    ///
    /// A guest that can't be asked yet is asked as soon as it can. A paused one
    /// is resumed first, because it can't act on the request.
    ///
    /// - Parameter forceLimit: How long after the grace period to keep trying
    ///   to force a guest that is in transition.
    /// - Returns: The guests that could not be stopped, and why.
    @MainActor
    public static func stopAll<ID: Hashable & Sendable>(
        _ guests: [ID: any StoppableGuest], gracePeriod: Duration, forceLimit: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(100)
    ) async -> [ID: any Error] {
        let graceEnd = ContinuousClock.now + gracePeriod
        return await withTaskGroup(of: (ID, (any Error)?).self) { group in
            for (id, guest) in guests {
                group.addTask {
                    do {
                        await askToStop(guest, until: graceEnd, pollInterval: pollInterval)
                        try await force(guest, until: graceEnd + forceLimit, pollInterval: pollInterval)
                        return (id, nil)
                    } catch {
                        return (id, error)
                    }
                }
            }
            var failures: [ID: any Error] = [:]
            for await (id, error) in group { failures[id] = error }
            return failures
        }
    }

    /// Returns when the guest has stopped or the grace period is over.
    @MainActor
    private static func askToStop(
        _ guest: any StoppableGuest, until deadline: ContinuousClock.Instant, pollInterval: Duration
    ) async {
        var asked = false
        while !guest.isStopped, ContinuousClock.now < deadline {
            // A request that fails is made again: the guest may have changed
            // state in between. What never works ends in the forced stop.
            if !asked, guest.isPaused { try? await guest.resume() }
            if !asked, guest.canRequestStop { asked = (try? guest.requestStop()) != nil }
            try? await Task.sleep(for: pollInterval)
        }
    }

    @MainActor
    private static func force(
        _ guest: any StoppableGuest, until deadline: ContinuousClock.Instant, pollInterval: Duration
    ) async throws {
        while !guest.isStopped {
            if guest.canStop { return try await guest.stop() }
            guard ContinuousClock.now < deadline else { throw Failure.neverStoppable }
            try await Task.sleep(for: pollInterval)
        }
    }
}
