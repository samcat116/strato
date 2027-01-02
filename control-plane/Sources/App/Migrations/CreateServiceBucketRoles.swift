import Fluent
import SQLKit

/// A service account can have one independent role per project gateway account.
struct CreateServiceBucketRoles: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE TABLE service_bucket_roles (
                id uuid PRIMARY KEY,
                service_account_id uuid NOT NULL REFERENCES service_accounts(id) ON DELETE CASCADE,
                account_id uuid NOT NULL REFERENCES object_storage_accounts(id) ON DELETE CASCADE,
                issuer text NOT NULL,
                trust_domain text NOT NULL,
                generation bigint NOT NULL DEFAULT 1,
                observed_generation bigint NOT NULL DEFAULT 0,
                last_error text,
                UNIQUE (account_id, service_account_id)
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX service_bucket_owner ON service_bucket_roles (service_account_id)").run()
        try await sql.raw(
            """
            CREATE TABLE service_bucket_grants (
                role_id uuid NOT NULL REFERENCES service_bucket_roles(id) ON DELETE CASCADE ON UPDATE CASCADE,
                bucket_id uuid NOT NULL REFERENCES object_storage_buckets(id) ON DELETE CASCADE,
                access text NOT NULL CHECK (access IN ('read', 'readWrite')),
                PRIMARY KEY (role_id, bucket_id)
            )
            """
        ).run()
        try await sql.raw("CREATE INDEX service_bucket_target ON service_bucket_grants (bucket_id)").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("DROP TABLE service_bucket_grants").run()
        try await sql.raw("DROP TABLE service_bucket_roles").run()
    }
}
