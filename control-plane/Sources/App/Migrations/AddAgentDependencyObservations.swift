import Fluent

/// Persists the latest typed dependency-health snapshot carried by agent
/// registration and heartbeats (STR-237).
struct AddAgentDependencyObservations: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema("agents")
            .field(
                "dependency_observations", .array(of: .json), .required,
                .custom("DEFAULT '{}'")
            )
            .field("dependency_observations_received_at", .datetime)
            .update()
    }

    func revert(on database: Database) async throws {
        try await database.schema("agents")
            .deleteField("dependency_observations_received_at")
            .deleteField("dependency_observations")
            .update()
    }
}
