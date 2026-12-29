import Fluent
import SQLKit

/// The S3 access keys of projects (#1680).
struct CreateObjectStorageKeys: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await CreateObjectStorageGateways.setPurposes(
            [
                "ceph_cluster_observer_keyring", "ceph_project_keyring", "object_storage_gateway_key",
                "object_storage_access_key",
            ], on: sql)
        try await sql.raw(
            """
            CREATE TABLE object_storage_keys (
                id uuid PRIMARY KEY,
                account_id uuid NOT NULL REFERENCES object_storage_accounts(id) ON DELETE RESTRICT,
                name text NOT NULL,
                access text NOT NULL,
                access_key text NOT NULL,
                secret_ref uuid REFERENCES stored_secrets(id) ON DELETE RESTRICT,
                expires_at timestamp with time zone,
                replaced_by_id uuid,
                generation bigint NOT NULL,
                observed_generation bigint NOT NULL,
                last_error text,
                deletion_requested_at timestamp with time zone,
                created_at timestamp with time zone,
                updated_at timestamp with time zone,
                CONSTRAINT uq_object_storage_keys_access_key UNIQUE (access_key),
                CONSTRAINT ck_object_storage_keys_access CHECK (access IN ('read', 'readWrite'))
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX idx_object_storage_keys_account ON object_storage_keys (account_id)").run()
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_object_storage_keys_name ON object_storage_keys (account_id, name)
            WHERE replaced_by_id IS NULL AND deletion_requested_at IS NULL
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE object_storage_key_buckets (
                id uuid PRIMARY KEY,
                key_id uuid NOT NULL REFERENCES object_storage_keys(id) ON DELETE CASCADE,
                bucket_id uuid NOT NULL REFERENCES object_storage_buckets(id) ON DELETE CASCADE,
                CONSTRAINT uq_object_storage_key_buckets UNIQUE (key_id, bucket_id)
            )
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_object_storage_key_buckets_bucket ON object_storage_key_buckets (bucket_id)"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("DROP TABLE object_storage_key_buckets").run()
        try await sql.raw("DROP TABLE object_storage_keys").run()
        try await sql.raw("DELETE FROM stored_secrets WHERE purpose = 'object_storage_access_key'").run()
        try await CreateObjectStorageGateways.setPurposes(
            ["ceph_cluster_observer_keyring", "ceph_project_keyring", "object_storage_gateway_key"], on: sql)
    }
}
