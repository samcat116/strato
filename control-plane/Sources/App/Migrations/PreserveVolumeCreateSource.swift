import Fluent
import SQLKit

/// ON DELETE SET NULL must not turn a copy into a blank create. Remember the
/// loss at the FK write itself, including for volumes created before this migration.
struct PreserveVolumeCreateSource: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE volumes
                ADD COLUMN create_source_lost boolean NOT NULL DEFAULT false,
                ADD COLUMN create_artifact_id uuid
            """
        ).run()
        // Pin the artifact still present for in-flight creates on upgrade.
        // Earlier deletions that already nulled the FK cannot be reconstructed.
        try await sql.raw(
            """
            UPDATE volumes v SET create_artifact_id = a.id
            FROM image_artifacts a
            WHERE v.source_image_id = a.image_id AND v.source_volume_id IS NULL
              AND v.observed_generation = 0 AND v.desired_status = 'Present'
              AND a.kind = CASE WHEN v.type = 'boot' AND EXISTS (
                  SELECT FROM vms WHERE id = v.vm_id AND hypervisor_type = 'firecracker'
              ) THEN 'rootfs' ELSE 'disk-image' END
            """
        ).run()
        try await sql.raw(
            """
            CREATE FUNCTION preserve_volume_create_source() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF OLD.create_source_lost OR
                   (OLD.source_volume_id IS NOT NULL AND NEW.source_volume_id IS NULL) OR
                   (OLD.source_volume_id IS NULL AND OLD.source_image_id IS NOT NULL AND NEW.source_image_id IS NULL)
                THEN
                    NEW.create_source_lost := true;
                END IF;
                RETURN NEW;
            END
            $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER preserve_volume_create_source
            BEFORE UPDATE OF source_image_id, source_volume_id, create_source_lost ON volumes
            FOR EACH ROW EXECUTE FUNCTION preserve_volume_create_source()
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TRIGGER preserve_volume_create_source ON volumes").run()
        try await sql.raw("DROP FUNCTION preserve_volume_create_source()").run()
        try await sql.raw("ALTER TABLE volumes DROP COLUMN create_source_lost, DROP COLUMN create_artifact_id").run()
    }
}
