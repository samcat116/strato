import Fluent
import SQLKit

/// Labels and annotations on sandboxes, images, volumes and every kind of
/// snapshot (STR-466). Existing rows start with none, snapshots included: there
/// were no labels on what they were taken from.
struct AddLabelsToStorageResources: AsyncMigration {
    private static let tables = [
        "sandboxes", "images", "volumes", "volume_snapshots", "sandbox_snapshots", "vm_snapshots",
    ]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for table in Self.tables {
            try await AddLabelsAndAnnotations.addColumn("labels", to: table, on: sql)
            try await AddLabelsAndAnnotations.addColumn("annotations", to: table, on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for table in Self.tables {
            try await sql.raw("ALTER TABLE \(ident: table) DROP COLUMN annotations, DROP COLUMN labels").run()
        }
    }
}
