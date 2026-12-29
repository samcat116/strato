import Fluent
import SQLKit

/// The S3 gateways that operators registered for their sites (#1676).
struct CreateObjectStorageGateways: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await Self.setPurposes(
            ["ceph_cluster_observer_keyring", "ceph_project_keyring", "object_storage_gateway_key"], on: sql)
        try await sql.raw(
            """
            CREATE TABLE object_storage_gateways (
                id uuid PRIMARY KEY,
                site_id uuid NOT NULL REFERENCES sites(id) ON DELETE RESTRICT,
                endpoint text NOT NULL,
                admin_endpoint text NOT NULL,
                ca_certificates text,
                access_key text NOT NULL,
                secret_key_ref uuid NOT NULL REFERENCES stored_secrets(id) ON DELETE RESTRICT,
                generation bigint NOT NULL,
                managing_agent_id uuid REFERENCES agents(id) ON DELETE SET NULL,
                release text,
                last_error text,
                observed_at timestamp with time zone,
                created_at timestamp with time zone,
                updated_at timestamp with time zone,
                CONSTRAINT uq_object_storage_gateways_site UNIQUE (site_id),
                CONSTRAINT uq_object_storage_gateways_secret UNIQUE (secret_key_ref)
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("DROP TABLE object_storage_gateways").run()
        try await sql.raw("DELETE FROM stored_secrets WHERE purpose = 'object_storage_gateway_key'").run()
        try await Self.setPurposes(["ceph_cluster_observer_keyring", "ceph_project_keyring"], on: sql)
    }

    private static func setPurposes(_ purposes: [String], on sql: any SQLDatabase) async throws {
        let list = purposes.map { "'\($0)'" }.joined(separator: ", ")
        try await sql.raw(
            """
            ALTER TABLE stored_secrets
                DROP CONSTRAINT ck_stored_secrets_purpose,
                ADD CONSTRAINT ck_stored_secrets_purpose CHECK (purpose IN (\(unsafeRaw: list)))
            """
        ).run()
    }
}
