import Fluent

/// Whether Strato's identity daemon is installed in a VM, and what its host
/// last knew of the daemon (STR-172). Existing VMs were created without the
/// vsock device that the daemon needs, so they stay off.
struct AddVMGuestIdentityDaemon: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(VM.schema)
            .field("guest_identity_enabled", .bool, .required, .sql(.default(false)))
            .field("guest_identity_observation", .json)
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(VM.schema)
            .deleteField("guest_identity_enabled")
            .deleteField("guest_identity_observation")
            .update()
    }
}
