import Fluent
import SQLKit

/// Labels and annotations on organizations, folders, projects and VMs (STR-465).
///
/// A VM's tags become its annotations by renaming the column. None becomes a
/// label: labels are for access decisions, and anyone who could update a VM
/// could write its tags.
struct AddLabelsAndAnnotations: AsyncMigration {
    private static let containers = ["organizations", "organizational_units", "projects"]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        try await sql.raw("ALTER TABLE vms RENAME COLUMN tags TO annotations").run()
        try await sql.raw("ALTER INDEX idx_vms_fleet_tags RENAME TO idx_vms_annotations").run()
        try await Self.addColumn("labels", to: "vms", on: sql)

        for table in Self.containers {
            try await Self.addColumn("labels", to: table, on: sql)
            try await Self.addColumn("annotations", to: table, on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        for table in Self.containers {
            try await sql.raw("ALTER TABLE \(ident: table) DROP COLUMN annotations, DROP COLUMN labels").run()
        }
        try await sql.raw("ALTER TABLE vms DROP COLUMN labels").run()
        try await sql.raw("ALTER INDEX idx_vms_annotations RENAME TO idx_vms_fleet_tags").run()
        try await sql.raw("ALTER TABLE vms RENAME COLUMN annotations TO tags").run()
    }

    /// Shared with the later migrations that add these columns to more tables.
    static func addColumn(_ column: String, to table: String, on sql: any SQLDatabase) async throws {
        try await sql.raw(
            "ALTER TABLE \(ident: table) ADD COLUMN \(ident: column) jsonb NOT NULL DEFAULT '{}'"
        ).run()
        try await sql.raw(
            """
            CREATE INDEX \(ident: "idx_\(table)_\(column)") ON \(ident: table)
            USING gin (\(ident: column) jsonb_path_ops)
            """
        ).run()
    }
}
