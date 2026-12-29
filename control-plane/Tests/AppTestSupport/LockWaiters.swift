import Fluent
import Foundation
import SQLKit
import Testing

/// Waits until this many connections to the test's database wait for a lock, so
/// that a test which holds the lock knows that they have come that far.
package func waitForLockWaiters(_ count: Int, on db: any Database) async throws {
    let sql = try #require(db as? any SQLDatabase)
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    var waiting = 0
    while ContinuousClock.now < deadline {
        waiting =
            try await sql.raw(
                """
                SELECT count(DISTINCT pid)::int AS waiting FROM pg_locks WHERE NOT granted AND pid IN
                (SELECT pid FROM pg_stat_activity WHERE datname = current_database())
                """
            ).first(decodingColumn: "waiting", as: Int.self) ?? 0
        if waiting >= count { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("\(waiting) connections wait for a lock, not \(count)")
}
