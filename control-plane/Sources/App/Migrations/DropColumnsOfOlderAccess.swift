import Fluent
import SQLKit

/// Drops what only servers from before policies read (#2141): the flag of system
/// admins, with the triggers that kept it in step, and the role of a membership.
///
/// Such a server stops working on this database, so none may run beside this one.
struct DropColumnsOfOlderAccess: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { database in
            let sql = try database.requireSQL()
            try await MoveSystemAdminsToPolicies.leaveFlagAlone(on: sql)
            try await sql.raw("ALTER TABLE users DROP COLUMN is_system_admin").run()
            try await sql.raw("ALTER TABLE user_organizations DROP COLUMN role_id").run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { database in
            let sql = try database.requireSQL()
            try await sql.raw("ALTER TABLE user_organizations ADD COLUMN role_id uuid").run()
            try await sql.raw("ALTER TABLE users ADD COLUMN is_system_admin boolean DEFAULT false NOT NULL").run()
            try await sql.raw(
                """
                UPDATE users SET is_system_admin = true WHERE id IN (
                    SELECT principal_id FROM role_bindings
                    WHERE node_type = 'platform' AND principal_type = 'user' AND expires_at IS NULL)
                """
            ).run()
            try await MoveSystemAdminsToPolicies.keepFlagInStep(on: sql)
        }
    }
}
