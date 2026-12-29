import Fluent
import SQLKit

/// S3 gateways that Strato runs on a site's own Ceph cluster (#1679).
struct AddManagedObjectStorageGateways: AsyncMigration {
    private static let purposes = [
        "ceph_cluster_observer_keyring", "ceph_project_keyring", "object_storage_gateway_key",
        "object_storage_access_key",
    ]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await CreateObjectStorageGateways.setPurposes(
            Self.purposes + ["object_storage_gateway_certificate_key"], on: sql)
        try await sql.raw(
            """
            ALTER TABLE object_storage_gateways
                ADD COLUMN managed boolean NOT NULL DEFAULT false,
                ADD COLUMN virtual_address text,
                ADD COLUMN certificate text,
                ADD COLUMN certificate_key_ref uuid REFERENCES stored_secrets(id) ON DELETE RESTRICT,
                ADD COLUMN data_layout text,
                ADD COLUMN deployed_at timestamp with time zone,
                ADD COLUMN deployed_settings jsonb,
                ADD CONSTRAINT uq_object_storage_gateways_certificate_key UNIQUE (certificate_key_ref)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            ALTER TABLE object_storage_gateways
                DROP COLUMN managed, DROP COLUMN virtual_address, DROP COLUMN certificate,
                DROP COLUMN certificate_key_ref, DROP COLUMN data_layout, DROP COLUMN deployed_at,
                DROP COLUMN deployed_settings
            """
        ).run()
        try await sql.raw(
            "DELETE FROM stored_secrets WHERE purpose = 'object_storage_gateway_certificate_key'"
        ).run()
        try await CreateObjectStorageGateways.setPurposes(Self.purposes, on: sql)
    }
}
