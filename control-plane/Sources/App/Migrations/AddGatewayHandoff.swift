import Fluent
import SQLKit

struct AddGatewayHandoff: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            ALTER TABLE sites ADD COLUMN uplink_revision uuid NOT NULL DEFAULT gen_random_uuid(),
                ADD COLUMN gateway_handoff jsonb
            """
        ).run()
        try await sql.raw("ALTER TABLE logical_networks ADD COLUMN gateway_observed_generation bigint").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE logical_networks DROP COLUMN gateway_observed_generation").run()
        try await sql.raw("ALTER TABLE sites DROP COLUMN gateway_handoff, DROP COLUMN uplink_revision").run()
    }
}
