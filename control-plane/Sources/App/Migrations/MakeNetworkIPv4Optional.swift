import Fluent
import SQLKit

/// Lets a network have only IPv6. Existing networks keep what they have.
struct MakeNetworkIPv4Optional: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            let sql = try db.requireSQL()
            try await sql.raw(
                """
                ALTER TABLE logical_networks
                    ALTER COLUMN subnet DROP NOT NULL,
                    ADD COLUMN router_mac text,
                    ADD CONSTRAINT ck_logical_networks_has_subnet
                        CHECK (subnet IS NOT NULL OR subnet6 IS NOT NULL)
                """
            ).run()
        }
    }

    /// Fails while a network without IPv4 exists, because there is no subnet to
    /// give it.
    func revert(on database: any Database) async throws {
        try await database.transaction { db in
            let sql = try db.requireSQL()
            try await sql.raw(
                """
                ALTER TABLE logical_networks
                    ALTER COLUMN subnet SET NOT NULL,
                    DROP COLUMN router_mac,
                    DROP CONSTRAINT ck_logical_networks_has_subnet
                """
            ).run()
        }
    }
}
