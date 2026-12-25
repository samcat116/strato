import Fluent
import SQLKit

/// Puts a volume back to one of its snapshots (STR-12).
struct AddVolumeRestores: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE volumes
                ADD COLUMN restore_generation bigint NOT NULL DEFAULT 0,
                ADD COLUMN restore_snapshot_id uuid
                    CONSTRAINT fk_volumes_restore_snapshot REFERENCES volume_snapshots (id) ON DELETE SET NULL
            """
        ).run()
        // The foreign key and every snapshot deletion look a snapshot up here.
        try await sql.raw(
            """
            CREATE INDEX idx_volumes_restore_snapshot_id ON volumes (restore_snapshot_id)
                WHERE restore_snapshot_id IS NOT NULL
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            "ALTER TABLE volumes DROP COLUMN restore_snapshot_id, DROP COLUMN restore_generation"
        ).run()
    }
}
