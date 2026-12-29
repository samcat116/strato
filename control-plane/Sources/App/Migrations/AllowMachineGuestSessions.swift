import Fluent
import SQLKit

/// Lets service accounts and workloads run commands in VMs (#2001): recorded
/// commands, interactive sessions and fleet runs say what kind of caller their
/// actor id names. Every row from before is a person's.
struct AllowMachineGuestSessions: AsyncMigration {
    private static let tables = ["vm_exec_sessions", "vm_fleet_runs"]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for table in Self.tables {
            // The default also covers rows an older replica writes during the upgrade.
            try await sql.raw(
                """
                ALTER TABLE \(ident: table) ADD COLUMN actor_type text NOT NULL DEFAULT 'user',
                ADD CONSTRAINT \(ident: "ck_\(table)_actor_type")
                CHECK (actor_type IN ('user', 'service_account', 'workload'))
                """
            ).run()
        }
        try await sql.raw(
            """
            ALTER TABLE vm_command_executions DROP CONSTRAINT ck_vm_command_executions_actor_type,
            ADD CONSTRAINT ck_vm_command_executions_actor_type
            CHECK (actor_type IN ('user', 'service_account', 'workload'))
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        // What a machine ran can't be recorded in the older schema.
        try await sql.raw("DELETE FROM vm_command_executions WHERE actor_type <> 'user'").run()
        try await sql.raw(
            """
            ALTER TABLE vm_command_executions DROP CONSTRAINT ck_vm_command_executions_actor_type,
            ADD CONSTRAINT ck_vm_command_executions_actor_type CHECK (actor_type = 'user')
            """
        ).run()
        for table in Self.tables {
            try await sql.raw("DELETE FROM \(ident: table) WHERE actor_type <> 'user'").run()
            try await sql.raw("ALTER TABLE \(ident: table) DROP COLUMN actor_type").run()
        }
    }
}
