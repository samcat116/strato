import Fluent
import SQLKit

/// Why a mutation failed, on the `failed` row that records it (STR-460). Null
/// on every other row, and on guest configuration failures, whose reason is
/// never stored here.
struct AddResourceEventFailureReason: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE resource_events ADD COLUMN failure_reason text").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE resource_events DROP COLUMN failure_reason").run()
    }
}
