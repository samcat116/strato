import Fluent
import SQLKit

/// STR-433: how a site reaches the outside network. Null in every column means
/// that the site takes its uplink from its agents' configuration.
struct AddSiteUplinkSettings: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE sites
                ADD COLUMN uplink_type text,
                ADD COLUMN uplink_gateway text,
                ADD COLUMN uplink_gateway6 text,
                ADD COLUMN uplink_as_number bigint,
                ADD COLUMN uplink_gateway_host_ids uuid[],
                ADD CONSTRAINT ck_sites_uplink CHECK ((uplink_type IS NULL) = (uplink_gateway IS NULL))
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE sites
                DROP COLUMN uplink_type, DROP COLUMN uplink_gateway, DROP COLUMN uplink_gateway6,
                DROP COLUMN uplink_as_number, DROP COLUMN uplink_gateway_host_ids
            """
        ).run()
    }
}
