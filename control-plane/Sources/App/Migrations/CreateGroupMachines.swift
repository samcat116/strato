import Fluent
import SQLKit

/// The machines in a group (#2007): service accounts, and the workloads whose
/// registration a VM or sandbox acts through.
///
/// Its own table, because a server from before this change reads `user_groups`
/// as people. It doesn't see these rows: until every server is updated, neither
/// what a group allows nor what it blocks counts for the machines in it.
struct CreateGroupMachines: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            CREATE TABLE group_machines (
                id uuid PRIMARY KEY,
                group_id uuid NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
                service_account_id uuid REFERENCES service_accounts (id) ON DELETE CASCADE,
                registration_id uuid REFERENCES workload_registrations (id) ON DELETE CASCADE,
                created_at timestamptz,
                CONSTRAINT ck_group_machines_one CHECK (num_nonnulls(service_account_id, registration_id) = 1),
                CONSTRAINT uq_group_machines_service_account UNIQUE (group_id, service_account_id),
                CONSTRAINT uq_group_machines_registration UNIQUE (group_id, registration_id)
            )
            """
        ).run()
        // Every check asks for the groups of its caller.
        for column in ["service_account_id", "registration_id"] {
            try await sql.raw(
                """
                CREATE INDEX \(ident: "idx_group_machines_\(column)") ON group_machines (\(ident: column))
                WHERE \(ident: column) IS NOT NULL
                """
            ).run()
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE group_machines").run()
    }
}
