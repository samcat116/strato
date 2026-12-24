import Fluent
import SQLKit

/// STR-427: the SOA serial last given to each exported zone file.
///
/// Keyed by the file's zone name rather than by `dns_zones.id`, because reverse
/// zones are derived and have no row. Rows outlive the zone being on: a
/// secondary DNS server ignores a serial lower than one it has seen, so a zone
/// turned back on must continue from its old serial.
struct CreateDNSZoneSerials: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            CREATE TABLE dns_zone_serials (
                name text PRIMARY KEY,
                serial bigint NOT NULL CHECK (serial BETWEEN 1 AND 4294967295),
                content_hash text NOT NULL
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE dns_zone_serials").run()
    }
}
