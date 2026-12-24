import Fluent
import SQLKit

/// STR-438: what decides which hosts can be a project's gateway, and which one
/// is. All of it is reported by agents and null until they have.
struct AddGatewayHostState: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE agents ADD COLUMN ovn_chassis_name text, ADD COLUMN uplink_ready boolean").run()
        try await sql.raw("ALTER TABLE logical_networks ADD COLUMN gateway_chassis text").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE logical_networks DROP COLUMN gateway_chassis").run()
        try await sql.raw("ALTER TABLE agents DROP COLUMN ovn_chassis_name, DROP COLUMN uplink_ready").run()
    }
}
