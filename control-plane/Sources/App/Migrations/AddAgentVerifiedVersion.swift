import Fluent
import SQLKit

/// The version at which an agent last passed the check after an update (#2274).
struct AddAgentVerifiedVersion: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE agents ADD COLUMN update_verified_version text").run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE agents DROP COLUMN update_verified_version").run()
    }
}
