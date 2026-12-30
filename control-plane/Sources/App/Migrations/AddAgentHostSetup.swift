import Fluent

/// How a host's setup compares with what its agent's release would set up, for
/// the Agents page.
struct AddAgentHostSetup: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("agents")
            .field("host_setup", .json)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("agents")
            .deleteField("host_setup")
            .update()
    }
}
