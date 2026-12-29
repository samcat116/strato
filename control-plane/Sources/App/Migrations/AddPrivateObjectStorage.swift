import Fluent
import SQLKit

/// Networks whose guests reach the site's S3 gateway at a private address (#1683).
struct AddPrivateObjectStorage: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            "ALTER TABLE logical_networks ADD COLUMN private_object_storage boolean NOT NULL DEFAULT false"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("ALTER TABLE logical_networks DROP COLUMN private_object_storage").run()
    }
}
