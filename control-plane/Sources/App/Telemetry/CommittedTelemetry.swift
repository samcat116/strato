import Fluent
import NIOConcurrencyHelpers

/// Measurements of something the database records, held back until it has.
///
/// Helpers such as `ResourceConvergence.recordSuccess` open a transaction of
/// their own, but some callers already have one open. Then theirs commits
/// nothing: the caller's can still roll back, the work is tried again, and what
/// was measured the first time would count twice.
enum CommittedTelemetry {
    typealias Measurement = @Sendable () -> Void

    @TaskLocal fileprivate static var pending: NIOLockedValueBox<[Measurement]>?

    /// Takes the measurement now, or once the surrounding
    /// ``FluentKit/Database/measuredTransaction(_:)`` has committed.
    static func record(_ measurement: @escaping Measurement) {
        guard let pending else { return measurement() }
        pending.withLockedValue { $0.append(measurement) }
    }
}

extension Database {
    /// A transaction around work that measures what it records. Use it wherever
    /// a reap or a convergence verdict runs inside a transaction of the caller's.
    func measuredTransaction<T: Sendable>(
        _ closure: @escaping @Sendable (any Database) async throws -> T
    ) async throws -> T {
        let pending = NIOLockedValueBox<[CommittedTelemetry.Measurement]>([])
        let result = try await transaction { tx in
            try await CommittedTelemetry.$pending.withValue(pending) { try await closure(tx) }
        }
        for measurement in pending.withLockedValue({ $0 }) { CommittedTelemetry.record(measurement) }
        return result
    }
}
