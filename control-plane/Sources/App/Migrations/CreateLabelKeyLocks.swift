import Fluent
import SQLKit

/// Label keys that are locked at an organization or folder (issue #1842).
struct CreateLabelKeyLocks: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        try await sql.raw(
            """
            CREATE TABLE label_key_locks (
                id uuid CONSTRAINT label_key_locks_pkey PRIMARY KEY,
                organization_id uuid NOT NULL
                    CONSTRAINT fk_label_key_locks_organization REFERENCES organizations (id) ON DELETE CASCADE,
                folder_id uuid
                    CONSTRAINT fk_label_key_locks_folder REFERENCES organizational_units (id) ON DELETE CASCADE,
                key text NOT NULL,
                created_by uuid,
                created_at timestamptz
            )
            """
        ).run()
        // Two, because a unique index takes every NULL for a different folder.
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_label_key_locks_organization ON label_key_locks (organization_id, key)
            WHERE folder_id IS NULL
            """
        ).run()
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_label_key_locks_folder ON label_key_locks (folder_id, key)
            WHERE folder_id IS NOT NULL
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE label_key_locks").run()
    }
}
