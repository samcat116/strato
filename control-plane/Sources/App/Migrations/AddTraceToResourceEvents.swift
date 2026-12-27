import Fluent
import SQLKit

/// The trace of the request that asked for a mutation (STR-463), as a W3C
/// `traceparent`. Null when the request was not traced, and for every row from
/// before this column.
struct AddTraceToResourceEvents: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE resource_events ADD COLUMN traceparent text").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE resource_events DROP COLUMN traceparent").run()
    }
}
