import Fluent
import SQLKit

/// Which buckets VMs may use without a key (#1682).
struct CreateObjectStorageRoles: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            CREATE TABLE object_storage_roles (
                id uuid PRIMARY KEY,
                vm_id uuid NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
                account_id uuid NOT NULL REFERENCES object_storage_accounts(id) ON DELETE CASCADE,
                generation bigint NOT NULL,
                observed_generation bigint NOT NULL,
                last_error text,
                created_at timestamp with time zone,
                updated_at timestamp with time zone,
                CONSTRAINT uq_object_storage_roles_vm UNIQUE (vm_id)
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX idx_object_storage_roles_account ON object_storage_roles (account_id)").run()
        try await sql.raw(
            """
            CREATE TABLE object_storage_role_buckets (
                id uuid PRIMARY KEY,
                role_id uuid NOT NULL REFERENCES object_storage_roles(id) ON DELETE CASCADE,
                bucket_id uuid NOT NULL REFERENCES object_storage_buckets(id) ON DELETE CASCADE,
                access text NOT NULL,
                CONSTRAINT uq_object_storage_role_buckets UNIQUE (role_id, bucket_id),
                CONSTRAINT ck_object_storage_role_buckets_access CHECK (access IN ('read', 'readWrite'))
            )
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_object_storage_role_buckets_bucket ON object_storage_role_buckets (bucket_id)"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("DROP TABLE object_storage_role_buckets").run()
        try await sql.raw("DROP TABLE object_storage_roles").run()
    }
}
