import Fluent
import SQLKit
import Vapor

/// STR-13: one row per live migration of a VM. At most one is active per VM,
/// which the database enforces.
struct CreateVMMigrations: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw(
            """
            CREATE TABLE vm_migrations (
                id uuid PRIMARY KEY,
                vm_id uuid NOT NULL REFERENCES vms (id) ON DELETE CASCADE,
                source_agent_id uuid NOT NULL,
                target_agent_id uuid NOT NULL,
                status text NOT NULL,
                requested_by_id uuid REFERENCES users (id) ON DELETE SET NULL,
                source_phase text,
                target_phase text,
                source_settled boolean NOT NULL,
                target_ready boolean NOT NULL,
                cancel_requested boolean NOT NULL,
                error text,
                transferred_bytes bigint,
                remaining_bytes bigint,
                downtime_ms bigint,
                deadline timestamptz NOT NULL,
                finished_at timestamptz,
                created_at timestamptz,
                CONSTRAINT ck_vm_migrations_status CHECK (status IN (
                    'running', 'cancelling', 'completing', 'reverting', 'succeeded', 'failed', 'cancelled')),
                CONSTRAINT ck_vm_migrations_agents CHECK (source_agent_id <> target_agent_id)
            )
            """
        ).run()
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_vm_migrations_active ON vm_migrations (vm_id)
            WHERE status IN ('running', 'cancelling', 'completing', 'reverting')
            """
        ).run()
        try await sql.raw("CREATE INDEX idx_vm_migrations_vm ON vm_migrations (vm_id, created_at DESC)").run()
        // Read on every desired-state assembly and every report.
        for column in ["source_agent_id", "target_agent_id"] {
            try await sql.raw(
                """
                CREATE INDEX \(ident: "idx_vm_migrations_open_\(column)") ON vm_migrations (\(ident: column))
                WHERE status IN ('running', 'cancelling', 'completing', 'reverting') OR NOT source_settled
                """
            ).run()
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("DROP TABLE IF EXISTS vm_migrations").run()
    }
}
