import Fluent
import SQLKit

struct AddLiveVolumeBackup: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("""
            ALTER TABLE volume_snapshots
              ADD COLUMN live_backup_vm_id uuid,
              ADD COLUMN capture_consistency text
            """).run()
        // The owner is immutable, even if the volume is detached later.
        // Publication releases the claim. A cancelled push retains it until
        // the agent has confirmed cleanup and the row has been reaped.
        try await sql.raw("""
            CREATE UNIQUE INDEX volume_snapshots_pending_push ON volume_snapshots (live_backup_vm_id)
              WHERE live_backup_vm_id IS NOT NULL AND storage_path IS NULL
            """).run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("""
            ALTER TABLE volume_snapshots DROP COLUMN live_backup_vm_id, DROP COLUMN capture_consistency
            """).run()
    }
}
