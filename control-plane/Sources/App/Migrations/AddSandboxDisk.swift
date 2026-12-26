import Fluent
import SQLKit

/// The size of a sandbox's root disk. Null for sandboxes from before it could
/// be chosen, whose disk is as large as their image plus a little headroom.
/// Since such a disk is sparse, a snapshot also records what its export carries.
struct AddSandboxDisk: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sandboxes ADD COLUMN disk bigint CHECK (disk > 0)").run()
        try await sql.raw("ALTER TABLE sandbox_snapshots ADD COLUMN export_size bigint").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sandbox_snapshots DROP COLUMN export_size").run()
        try await sql.raw("ALTER TABLE sandboxes DROP COLUMN disk").run()
    }
}
