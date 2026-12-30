import Fluent

/// What an update would do to an agent's host, as its agent found out (#2136).
struct AddAgentUpdatePreview: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("agents")
            .field("update_preview", .json)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("agents")
            .deleteField("update_preview")
            .update()
    }
}
