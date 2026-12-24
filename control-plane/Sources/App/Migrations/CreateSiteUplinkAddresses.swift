import Fluent
import SQLKit

/// STR-425: an uplink address for each project router at a site.
///
/// A site without a range has no rows, and its routers keep using the one
/// address in the agent's `[ovn_uplink]` configuration.
struct CreateSiteUplinkAddresses: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sites ADD COLUMN uplink_cidr text, ADD COLUMN uplink_cidr6 text").run()
        try await sql.raw(
            """
            CREATE TABLE site_uplink_addresses (
                id uuid PRIMARY KEY,
                site_id uuid NOT NULL REFERENCES sites (id) ON DELETE CASCADE,
                project_id uuid NOT NULL REFERENCES projects (id) ON DELETE CASCADE,
                address text NOT NULL,
                address6 text,
                CONSTRAINT uq_site_uplink_addresses_project UNIQUE (project_id, site_id),
                CONSTRAINT uq_site_uplink_addresses_address UNIQUE (site_id, address),
                CONSTRAINT uq_site_uplink_addresses_address6 UNIQUE (site_id, address6)
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE site_uplink_addresses").run()
        try await sql.raw("ALTER TABLE sites DROP COLUMN uplink_cidr, DROP COLUMN uplink_cidr6").run()
    }
}
