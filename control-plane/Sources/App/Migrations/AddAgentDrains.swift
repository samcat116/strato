import Fluent
import SQLKit

/// #2133: hosts that take no new work, and the VMs that are moved off one.
struct AddAgentDrains: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            ALTER TABLE agents
                ADD COLUMN cordoned boolean NOT NULL DEFAULT false,
                ADD COLUMN drain_status text,
                ADD COLUMN drain_requested_by_id uuid REFERENCES users (id) ON DELETE SET NULL,
                ADD COLUMN drain_started_at timestamptz,
                ADD COLUMN drain_ended_at timestamptz,
                ADD CONSTRAINT ck_agents_drain_status
                    CHECK (drain_status IN ('running', 'stopped', 'finished')),
                ADD CONSTRAINT ck_agents_drain_cordoned CHECK (cordoned OR drain_status IS NULL)
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE agent_drain_items (
                id uuid PRIMARY KEY,
                agent_id uuid NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
                vm_id uuid NOT NULL REFERENCES vms (id) ON DELETE CASCADE,
                status text NOT NULL,
                migration_id uuid,
                failed_moves integer NOT NULL,
                reason text,
                waiting_since timestamptz,
                next_try_at timestamptz NOT NULL,
                CONSTRAINT uq_agent_drain_items_vm UNIQUE (agent_id, vm_id),
                CONSTRAINT ck_agent_drain_items_status CHECK (status IN ('waiting', 'moving', 'moved', 'stays'))
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX idx_agent_drain_items_vm ON agent_drain_items (vm_id)").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("DROP TABLE IF EXISTS agent_drain_items").run()
        try await sql.raw(
            """
            ALTER TABLE agents
                DROP COLUMN cordoned, DROP COLUMN drain_status, DROP COLUMN drain_requested_by_id,
                DROP COLUMN drain_started_at, DROP COLUMN drain_ended_at
            """
        ).run()
    }
}
