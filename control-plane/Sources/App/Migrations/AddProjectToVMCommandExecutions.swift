import Fluent
import SQLKit

/// The project a VM command ran in, so an API key limited to one project can
/// follow the commands its owner started there (STR-584). Backfilled from the VM
/// while it still exists. No foreign key, like the row's other snapshots.
struct AddProjectToVMCommandExecutions: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE vm_command_executions ADD COLUMN project_id uuid").run()
        try await sql.raw(
            """
            UPDATE vm_command_executions
            SET project_id = vms.project_id
            FROM vms
            WHERE vms.id = vm_command_executions.vm_id
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE vm_command_executions DROP COLUMN project_id").run()
    }
}
