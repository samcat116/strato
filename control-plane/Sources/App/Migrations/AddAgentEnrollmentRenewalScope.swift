import Fluent

/// STR-424: whether a credential renewal was authorized for a node that hosts
/// another organization's workloads. NULL, on every existing row, means no.
struct AddAgentEnrollmentRenewalScope: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(AgentEnrollment.schema)
            .field("renewal_covers_foreign_workloads", .bool)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(AgentEnrollment.schema)
            .deleteField("renewal_covers_foreign_workloads")
            .update()
    }
}
