import Fluent
import SQLKit

/// Copies of volume snapshots in object storage, and volumes made from them
/// (STR-12).
struct CreateVolumeSnapshotExports: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        // An export outlives its snapshot while a later export or a new volume
        // needs it, and its project while its files are being deleted. The
        // sweep removes both kinds.
        try await sql.raw(
            """
            CREATE TABLE volume_snapshot_exports (
                id uuid PRIMARY KEY,
                snapshot_id uuid UNIQUE REFERENCES volume_snapshots (id) ON DELETE SET NULL,
                project_id uuid NOT NULL,
                environment text NOT NULL,
                base_export_id uuid REFERENCES volume_snapshot_exports (id) ON DELETE RESTRICT,
                chain_length integer NOT NULL,
                volume_size bigint NOT NULL,
                attempt_id uuid,
                stored_bytes bigint,
                created_at timestamptz NOT NULL DEFAULT now(),
                completed_at timestamptz,
                CONSTRAINT ck_volume_snapshot_exports_completed
                    CHECK ((completed_at IS NULL) = (attempt_id IS NULL)
                        AND (completed_at IS NULL) = (stored_bytes IS NULL))
            )
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_volume_snapshot_exports_base ON volume_snapshot_exports (base_export_id)"
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_volume_snapshot_exports_project ON volume_snapshot_exports (project_id)"
        ).run()
        try await sql.raw(
            """
            CREATE TABLE volume_snapshot_export_parts (
                export_id uuid NOT NULL REFERENCES volume_snapshot_exports (id) ON DELETE CASCADE,
                attempt_id uuid NOT NULL,
                number integer NOT NULL,
                object_id uuid NOT NULL,
                size_bytes bigint NOT NULL,
                sha256 text NOT NULL,
                PRIMARY KEY (export_id, attempt_id, number)
            )
            """
        ).run()
        try await sql.raw(
            """
            ALTER TABLE volume_snapshots
                ADD COLUMN export_desired boolean NOT NULL DEFAULT false,
                ADD COLUMN exported_at timestamptz
            """
        ).run()
        // `source_snapshot_id` only says where a volume came from.
        // `source_export_id` keeps the files until the volume has its data.
        try await sql.raw(
            """
            ALTER TABLE volumes
                ADD COLUMN source_snapshot_id uuid,
                ADD COLUMN source_export_id uuid
                    CONSTRAINT fk_volumes_source_export
                    REFERENCES volume_snapshot_exports (id) ON DELETE RESTRICT
            """
        ).run()
        try await sql.raw(
            """
            CREATE INDEX idx_volumes_source_export_id ON volumes (source_export_id)
                WHERE source_export_id IS NOT NULL
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE volumes DROP COLUMN source_export_id, DROP COLUMN source_snapshot_id").run()
        try await sql.raw("ALTER TABLE volume_snapshots DROP COLUMN exported_at, DROP COLUMN export_desired").run()
        try await sql.raw("DROP TABLE volume_snapshot_export_parts").run()
        try await sql.raw("DROP TABLE volume_snapshot_exports").run()
    }
}
