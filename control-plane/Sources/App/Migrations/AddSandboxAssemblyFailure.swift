import Fluent
import SQLKit

struct AddSandboxAssemblyFailure: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE sandboxes
                ADD COLUMN desired_state_assembly_error text,
                ADD COLUMN desired_state_assembly_error_generation bigint,
                ADD COLUMN desired_state_assembly_error_at timestamptz
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE sandboxes
                DROP COLUMN desired_state_assembly_error,
                DROP COLUMN desired_state_assembly_error_generation,
                DROP COLUMN desired_state_assembly_error_at
            """
        ).run()
    }
}
