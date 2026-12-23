import Fluent
import SQLKit

/// STR-426: whether clients outside the overlay may resolve a zone.
///
/// Zone names are unique per project, but outside clients share one namespace,
/// so the partial index makes them unique among the zones that are on. It is the
/// backstop for `DNSZoneService.assertInboundNameAvailable`, which also refuses
/// parent and child names an index cannot compare.
struct AddInboundToDNSZone: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE dns_zones ADD COLUMN inbound_enabled boolean NOT NULL DEFAULT false").run()
        try await sql.raw("CREATE UNIQUE INDEX uq_dns_zones_inbound_name ON dns_zones (name) WHERE inbound_enabled")
            .run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE dns_zones DROP COLUMN inbound_enabled").run()
    }
}
