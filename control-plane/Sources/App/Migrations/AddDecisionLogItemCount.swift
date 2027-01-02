import Fluent
import SQLKit

/// How many items of a list one decision-log entry stands for. Existing entries
/// stand for one each.
struct AddDecisionLogItemCount: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.requireSQL().raw(
            "ALTER TABLE iam_decision_logs ADD COLUMN item_count integer NOT NULL DEFAULT 1"
        ).run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE iam_decision_logs DROP COLUMN item_count").run()
    }
}
