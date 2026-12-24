import Fluent
import SQLKit

/// STR-447: what the hosts of a peered site share, and the addresses that show
/// whether they are in one subnet.
struct AddSiteUplinkPeering: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE agents ADD COLUMN host_addresses text[]").run()
        try await sql.raw(
            """
            ALTER TABLE sites
                ADD COLUMN uplink_shared_address text,
                ADD COLUMN uplink_shared_address6 text,
                ADD COLUMN uplink_peer_secret text,
                ADD CONSTRAINT ck_sites_uplink_peering CHECK (
                    (uplink_type IS NOT DISTINCT FROM 'peered') = (uplink_shared_address IS NOT NULL)
                    AND (uplink_shared_address IS NULL) = (uplink_peer_secret IS NULL)
                )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE sites
                DROP COLUMN uplink_shared_address, DROP COLUMN uplink_shared_address6,
                DROP COLUMN uplink_peer_secret
            """
        ).run()
        try await sql.raw("ALTER TABLE agents DROP COLUMN host_addresses").run()
    }
}
