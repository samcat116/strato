/// Turns the operator's connection budget for one replica into the
/// per-event-loop limit Fluent's Postgres driver takes.
///
/// The driver keeps a separate pool on every event loop and defaults each to a
/// single connection. A replica limited to one CPU has one event loop, so
/// without this it served every request, sweep and agent report through one
/// Postgres session. `DATABASE_POOL_SIZE` states the budget for the whole
/// replica instead, because that is the number an operator has to fit under
/// Postgres's `max_connections` together with every other replica.
struct DatabasePoolSizing: Equatable, Sendable {
    static let defaultPoolSize = 16
    static let maximumPoolSize = 10_000

    /// A request that opens a transaction and then needs a second connection
    /// on the same event loop waits for the pool timeout and fails if the loop
    /// only has one. Two is the test harness's size as well, so a path that
    /// passes there is not starved in production.
    static let minimumConnectionsPerEventLoop = 2

    let poolSize: Int
    let eventLoopCount: Int

    init(poolSize: Int, eventLoopCount: Int) {
        self.poolSize = poolSize
        self.eventLoopCount = max(1, eventLoopCount)
    }

    /// The budget divided across event loops, rounded up, and never below
    /// `minimumConnectionsPerEventLoop`.
    var connectionsPerEventLoop: Int {
        let share = (poolSize + eventLoopCount - 1) / eventLoopCount
        return max(Self.minimumConnectionsPerEventLoop, share)
    }

    /// What this replica can actually open. It exceeds `poolSize` when the
    /// budget does not divide evenly or the per-loop minimum applies.
    var maximumConnections: Int { connectionsPerEventLoop * eventLoopCount }
}
