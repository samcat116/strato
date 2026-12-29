import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

/// Runs `test`, then checks that the history of labels explains every label
/// there is, and names a caller for every change `test` made (issue #1839).
///
/// Wrapped around a suite that changes labels in every way the API offers, it
/// finds a path that saves a label without saying who did it.
package func withLabelHistoryChecked(_ app: Application, _ test: () async throws -> Void) async throws {
    let sql = try #require(app.db as? any SQLDatabase)
    let before = try #require(
        await sql.raw("SELECT clock_timestamp() AS instant").first(decodingColumn: "instant", as: Date.self))
    try await test()

    let unattributed = try await sql.raw(
        """
        SELECT resource_type || ' ' || key AS change FROM label_changes
        WHERE actor_type = 'system' AND created_at > \(bind: before)
        """
    ).all(decodingColumn: "change", as: String.self)
    #expect(unattributed == [], "These label changes name nobody")

    for table in RecordLabelChanges.tables {
        let unexplained = try await sql.raw(
            """
            WITH latest AS (
                SELECT DISTINCT ON (resource_id, key) resource_id, key, new_value FROM label_changes
                WHERE resource_type = \(bind: table.type.rawValue)
                ORDER BY resource_id, key, created_at DESC
            ), replayed AS (
                SELECT resource_id, jsonb_object_agg(key, new_value) AS labels FROM latest
                WHERE new_value IS NOT NULL GROUP BY resource_id
            )
            SELECT count(*) AS count FROM \(ident: table.name) r
            LEFT JOIN replayed ON replayed.resource_id = r.id
            WHERE r.labels <> COALESCE(replayed.labels, '{}'::jsonb)
            """
        ).first(decodingColumn: "count", as: Int.self)
        #expect(unexplained == 0, "The history doesn't lead to the labels in \(table.name)")
    }
}
