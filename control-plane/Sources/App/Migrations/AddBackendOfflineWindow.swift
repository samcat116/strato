import Fluent

struct AddBackendOfflineWindow: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(LoadBalancerBackend.schema)
            .field("offline_since", .datetime)
            .field("offline_generation", .int64)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(LoadBalancerBackend.schema)
            .deleteField("offline_generation")
            .deleteField("offline_since")
            .update()
    }
}
