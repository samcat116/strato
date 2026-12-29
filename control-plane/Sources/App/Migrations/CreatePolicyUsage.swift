import Fluent
import SQLKit

/// The last day on which each policy, and each permission of it, decided
/// something (#2039). It outlives the decision log, which is swept.
struct CreatePolicyUsage: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        try await sql.raw(
            """
            CREATE TABLE policy_usage (
                policy_id uuid NOT NULL REFERENCES policies (id) ON DELETE CASCADE,
                action text NOT NULL,
                last_day date NOT NULL,
                PRIMARY KEY (policy_id, action)
            )
            """
        ).run()
        // A policy that was never used has no rows. This tells whether it had the
        // time to be used, also for one that is older than this table.
        try await sql.raw(
            "ALTER TABLE policies ADD COLUMN usage_since timestamptz NOT NULL DEFAULT now()"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE policies DROP COLUMN usage_since").run()
        try await sql.raw("DROP TABLE policy_usage").run()
    }
}
