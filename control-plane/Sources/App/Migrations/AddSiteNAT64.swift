import Fluent
import SQLKit

struct AddSiteNAT64: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE sites ADD COLUMN nat64 text, ADD COLUMN nat64_prefix text").run()
        try await sql.raw("ALTER TABLE agents ADD COLUMN nat64_ready boolean").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE agents DROP COLUMN nat64_ready").run()
        try await sql.raw("ALTER TABLE sites DROP COLUMN nat64, DROP COLUMN nat64_prefix").run()
    }
}
