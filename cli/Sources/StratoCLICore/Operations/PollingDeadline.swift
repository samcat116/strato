import Foundation

/// A single monotonic budget covers sleeps, retries and the HTTP reads themselves.
struct PollingDeadline: Sendable {
    private let end: ContinuousClock.Instant
    private let timeoutError: CLIError

    init(timeout: Double, message: String) throws {
        // A sleep in nanoseconds must fit the system timer even for user input like 1e300.
        let maximum = UInt64.max / 1_000_000_000
        guard timeout.isFinite, timeout > 0, timeout <= Double(maximum) else {
            throw CLIError.config("--timeout must be positive and at most \(maximum) seconds.")
        }
        end = .now + .seconds(timeout)
        timeoutError = .timedOut(message)
    }

    func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < end else { throw timeoutError }
    }

    func pause(_ seconds: Double, using sleeper: @Sendable (Double) async throws -> Void) async throws {
        try check()
        let remaining = ContinuousClock.now.duration(to: end).components
        let available = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        try await sleeper(max(0, min(seconds, available)))
        try check()
    }

    func run<Value: Sendable>(_ poll: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await poll() }
            group.addTask {
                try await Task.sleep(until: end, clock: .continuous)
                throw timeoutError
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try check()
            return result
        }
    }
}
