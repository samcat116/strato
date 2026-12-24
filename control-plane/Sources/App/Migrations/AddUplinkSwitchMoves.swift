import Fluent
import SQLKit

/// STR-439: moving a site's project routers to its shared uplink switch.
struct AddUplinkSwitchMoves: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sites ADD COLUMN uplink_move_attempt integer NOT NULL DEFAULT 0").run()
        try await sql.raw(
            """
            ALTER TABLE site_uplink_addresses
                ADD COLUMN on_uplink_switch boolean,
                ADD COLUMN failed_move_attempt integer,
                ADD COLUMN move_error text
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE site_uplink_addresses
                DROP COLUMN on_uplink_switch, DROP COLUMN failed_move_attempt, DROP COLUMN move_error
            """
        ).run()
        try await sql.raw("ALTER TABLE sites DROP COLUMN uplink_move_attempt").run()
    }
}
