import Fluent

/// The CPU a VM's guest sees (STR-413). Existing VMs got their host's own CPU,
/// and keep it.
struct AddVMCPUType: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(VM.schema)
            .field("cpu_type", .string, .required, .sql(.default("host")))
            .update()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(VM.schema).deleteField("cpu_type").update()
    }
}
