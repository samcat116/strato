import Fluent
import SQLKit

/// The space that projects reserve on S3 gateways, and its limit in quotas
/// (#1676, #1678).
struct CreateObjectStorageAccounts: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            ALTER TABLE object_storage_gateways
                ADD COLUMN cluster_id text, ADD COLUMN managed_until timestamp with time zone
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE object_storage_tenants (
                id uuid PRIMARY KEY,
                organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
                name text NOT NULL,
                created_at timestamp with time zone,
                CONSTRAINT uq_object_storage_tenants_organization UNIQUE (organization_id),
                CONSTRAINT uq_object_storage_tenants_name UNIQUE (name)
            )
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE object_storage_accounts (
                id uuid PRIMARY KEY,
                gateway_id uuid NOT NULL REFERENCES object_storage_gateways(id) ON DELETE RESTRICT,
                project_id uuid NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
                account_id text NOT NULL,
                tenant text NOT NULL,
                reserved_bytes bigint NOT NULL,
                allowed_bytes bigint NOT NULL,
                generation bigint NOT NULL,
                observed_generation bigint NOT NULL,
                last_error text,
                deletion_requested_at timestamp with time zone,
                created_at timestamp with time zone,
                updated_at timestamp with time zone,
                CONSTRAINT uq_object_storage_accounts_project UNIQUE (project_id, gateway_id),
                CONSTRAINT uq_object_storage_accounts_account UNIQUE (account_id),
                CONSTRAINT ck_object_storage_accounts_reserved CHECK (reserved_bytes > 0)
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX idx_object_storage_accounts_gateway ON object_storage_accounts (gateway_id)")
            .run()
        try await sql.raw(
            """
            ALTER TABLE resource_quotas
                ADD COLUMN max_object_storage bigint,
                ADD COLUMN reserved_object_storage bigint NOT NULL DEFAULT 0
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            "ALTER TABLE resource_quotas DROP COLUMN reserved_object_storage, DROP COLUMN max_object_storage"
        ).run()
        try await sql.raw("DROP TABLE object_storage_accounts").run()
        try await sql.raw("DROP TABLE object_storage_tenants").run()
        try await sql.raw(
            "ALTER TABLE object_storage_gateways DROP COLUMN managed_until, DROP COLUMN cluster_id"
        ).run()
    }
}
