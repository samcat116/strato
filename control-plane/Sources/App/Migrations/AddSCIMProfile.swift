import Fluent
import SQLKit

/// The parts of a person's name as their identity provider sent them (#2197). Null for
/// accounts that SCIM hasn't changed since.
struct AddSCIMProfile: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE users ADD COLUMN scim_profile jsonb").run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL().raw("ALTER TABLE users DROP COLUMN scim_profile").run()
    }
}
