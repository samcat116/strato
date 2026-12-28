/// Waits for a guest that was asked to power off.
public enum GracefulShutdownWait {
    /// Polls `isPoweredOff` until it answers true or `budget` runs out, and
    /// returns whether the guest got there.
    ///
    /// A caller answers false by cutting the guest's power, so a read that
    /// fails is not an answer: a daemon that restarts or stalls for a moment
    /// says nothing about a guest that is still writing out its disks. It is
    /// asked again until the budget is spent. Cancellation throws for the same
    /// reason, because the wait then ended without any answer.
    public static func run(
        budget: Duration, interval: Duration, isPoweredOff: () async throws -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + budget
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if (try? await isPoweredOff()) == true { return true }
            try await Task.sleep(for: interval)
        }
        return false
    }
}
