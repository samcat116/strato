import Fluent
import SQLKit

struct AddLocalMigrationDisk: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE vm_migrations ADD COLUMN local_disk jsonb").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE vm_migrations DROP COLUMN local_disk").run()
    }
}
