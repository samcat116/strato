import Fluent

/// The site that the OVN database a host is configured with belongs to. Not a
/// foreign key: the database keeps naming a site that has been deleted.
struct AddAgentNetworkDatabaseSite: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("agents")
            .field("network_database_site_id", .uuid)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("agents")
            .deleteField("network_database_site_id")
            .update()
    }
}
