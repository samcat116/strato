import Fluent

/// How the certificates of a host's guests are doing, for the Workload Identity
/// page.
struct AddAgentGuestCertificateHealth: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("agents")
            .field("guest_certificate_health", .json)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("agents")
            .deleteField("guest_certificate_health")
            .update()
    }
}
