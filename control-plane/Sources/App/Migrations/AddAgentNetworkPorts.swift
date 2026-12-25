import Fluent

/// The network ports of a host's cards, for the Agents page.
struct AddAgentNetworkPorts: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("agents")
            .field("network_ports", .array(of: .json))
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("agents")
            .deleteField("network_ports")
            .update()
    }
}
