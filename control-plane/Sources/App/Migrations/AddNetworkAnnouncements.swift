import Fluent
import SQLKit

/// STR-448: a BGP site can announce a network's private subnets.
///
/// `announcement` is null while the network isn't announced. `route_table` is
/// null until the project first announces a network at the site.
struct AddNetworkAnnouncements: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE logical_networks ADD COLUMN announcement text").run()
        try await sql.raw(
            """
            ALTER TABLE site_uplink_addresses
                ADD COLUMN route_table integer,
                ADD CONSTRAINT uq_site_uplink_addresses_route_table UNIQUE (site_id, route_table)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE site_uplink_addresses DROP COLUMN route_table").run()
        try await sql.raw("ALTER TABLE logical_networks DROP COLUMN announcement").run()
    }
}
