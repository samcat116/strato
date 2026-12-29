import Fluent
import SQLKit

/// The labels that a policy matches on (#2010), as `StoredPolicyLabels`.
struct AddLabelsToPolicies: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE policies ADD COLUMN labels jsonb").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE policies DROP COLUMN labels").run()
    }
}
