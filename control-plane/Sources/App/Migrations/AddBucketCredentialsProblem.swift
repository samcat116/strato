import Fluent
import SQLKit

/// Why a VM's host can't get credentials for the VM's buckets (#2249).
struct AddBucketCredentialsProblem: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE object_storage_roles ADD COLUMN credentials_problem text")
            .run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE object_storage_roles DROP COLUMN credentials_problem").run()
    }
}
