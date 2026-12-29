import Fluent
import SQLKit

/// The S3 buckets of projects (#1678).
struct CreateObjectStorageBuckets: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            CREATE TABLE object_storage_buckets (
                id uuid PRIMARY KEY,
                account_id uuid NOT NULL REFERENCES object_storage_accounts(id) ON DELETE RESTRICT,
                project_id uuid NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
                gateway_id uuid NOT NULL REFERENCES object_storage_gateways(id) ON DELETE RESTRICT,
                tenant text NOT NULL,
                name text NOT NULL,
                object_lock boolean NOT NULL,
                versioning boolean NOT NULL,
                public_read boolean NOT NULL,
                expiration_days bigint,
                noncurrent_expiration_days bigint,
                generation bigint NOT NULL,
                observed_generation bigint NOT NULL,
                last_error text,
                deletion_requested_at timestamp with time zone,
                deletion_error text,
                emptying bigint NOT NULL,
                emptied bigint NOT NULL,
                emptying_error text,
                labels jsonb NOT NULL DEFAULT '{}'::jsonb,
                annotations jsonb NOT NULL DEFAULT '{}'::jsonb,
                created_at timestamp with time zone,
                updated_at timestamp with time zone,
                CONSTRAINT uq_object_storage_buckets_name UNIQUE (gateway_id, tenant, name)
            )
            """
        ).run()
        for column in ["account_id", "project_id"] {
            try await sql.raw(
                """
                CREATE INDEX \(ident: "idx_object_storage_buckets_\(column)")
                ON object_storage_buckets (\(ident: column))
                """
            ).run()
        }
        try await RecordLabelChanges.record(on: ObjectStorageBucket.schema, as: .bucket, in: sql)
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("DROP TABLE object_storage_buckets").run()
    }
}
