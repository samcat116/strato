import Fluent
import SQLKit
import Testing
import Vapor

@testable import App

/// Holds `key` while two requests queue behind it, and returns what they answered.
///
/// Each waiter is observed in PostgreSQL, so the requests really overlap.
///
/// - Parameters:
///   - inOrder: Whether `second` starts only once `first` waits.
///   - whileHeld: Runs once both wait, before the lock is released.
func admissionRace<Value: Sendable>(
    app: Application, key: AdvisoryLockKey, inOrder: Bool = false,
    first: @escaping @Sendable () async throws -> Value,
    second: @escaping @Sendable () async throws -> Value,
    whileHeld: (@Sendable () async throws -> Void)? = nil
) async throws -> [Value] {
    let (tasks, queued, held) = try await app.db.transaction { db in
        try await AdvisoryLock.acquireTransactionLock(key, on: db)
        let one = Task { try await first() }
        let firstQueued = inOrder ? await waitForWaiters(1, key: key, on: app.db) : true
        let two = Task { try await second() }
        let bothQueued = await waitForWaiters(2, key: key, on: app.db)
        // Nothing may throw past the tasks, which would outlive the fixture.
        let held = await Task { try await whileHeld?() }.result
        return ([one, two], firstQueued && bothQueued, held)
    }
    let results = await [tasks[0].result, tasks[1].result]
    #expect(queued, "Both must wait for the lock before it is released")
    try held.get()
    return try results.map { try $0.get() }
}

/// Whether `count` connections come to wait for the advisory lock `key`.
func waitForWaiters(_ count: Int, key: AdvisoryLockKey, on db: any Database) async -> Bool {
    guard let sql = db as? any SQLDatabase else { return false }
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < deadline {
        do {
            let waiting = try await sql.raw(
                """
                SELECT count(*)::int AS waiting FROM pg_locks
                WHERE locktype = 'advisory' AND NOT granted AND objsubid = 2
                  AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
                  AND classid::bigint = \(bind: Int64(key.namespace.rawValue))
                  AND objid::bigint = \(bind: Int64(UInt32(bitPattern: key.objectDigest)))
                """
            ).first(decodingColumn: "waiting", as: Int.self)
            if waiting == count { return true }
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record(error)
            return false
        }
    }
    return false
}
