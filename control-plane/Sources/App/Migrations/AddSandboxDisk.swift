import Fluent
import SQLKit

/// The size of a sandbox's root disk. Null for sandboxes from before it could
/// be chosen, whose disk is as large as their image plus a little headroom.
struct AddSandboxDisk: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sandboxes ADD COLUMN disk bigint CHECK (disk > 0)").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sandboxes DROP COLUMN disk").run()
    }
}
