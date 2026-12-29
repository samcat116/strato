import Fluent
import SQLKit

/// Labels and annotations on networks, floating IPs, load balancers, security
/// groups, DNS zones and records, service accounts, sites and agents (STR-467).
///
/// A site's free-form labels become its annotations, as a VM's tags did: anyone
/// who could manage the site could write them, so none may decide access.
struct AddLabelsToNetworkResources: AsyncMigration {
    private static let tables = [
        "logical_networks", "floating_ips", "load_balancers", "security_groups", "dns_zones", "dns_records",
        "service_accounts", "agents",
    ]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for table in Self.tables {
            try await AddLabelsAndAnnotations.addColumn("labels", to: table, on: sql)
            try await AddLabelsAndAnnotations.addColumn("annotations", to: table, on: sql)
        }
        try await sql.raw("ALTER TABLE sites RENAME COLUMN labels TO annotations").run()
        // A key had no rule about line breaks until now, and an edit that sends
        // one back would be refused. Keys that only differ in their line breaks get
        // a hash, so that none of their values is lost, and stay within the 128
        // characters that a key can have.
        try await sql.raw(
            #"""
            UPDATE sites SET annotations = (
                SELECT jsonb_object_agg(
                    CASE WHEN key = clean OR same = 1 THEN clean
                    ELSE left(clean, 119) || ' ' || left(md5(key), 8) END, value)
                FROM (
                    SELECT key, value, clean, count(*) OVER (PARTITION BY clean) AS same
                    FROM (
                        SELECT key, value, regexp_replace(key, '[\n\r]+', ' ', 'g') AS clean
                        FROM jsonb_each(annotations)) AS cleaned) AS counted)
            WHERE EXISTS (SELECT 1 FROM jsonb_object_keys(annotations) key WHERE key ~ '[\n\r]')
            """#
        ).run()
        try await sql.raw("CREATE INDEX idx_sites_annotations ON sites USING gin (annotations jsonb_path_ops)").run()
        try await AddLabelsAndAnnotations.addColumn("labels", to: "sites", on: sql)
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE sites DROP COLUMN labels").run()
        try await sql.raw("DROP INDEX idx_sites_annotations").run()
        try await sql.raw("ALTER TABLE sites RENAME COLUMN annotations TO labels").run()
        for table in Self.tables {
            try await sql.raw("ALTER TABLE \(ident: table) DROP COLUMN annotations, DROP COLUMN labels").run()
        }
    }
}
