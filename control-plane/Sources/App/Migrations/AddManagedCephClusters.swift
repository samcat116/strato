import Fluent
import SQLKit

/// Ceph clusters that Strato creates and runs (STR-157), beside the external
/// ones it already knew.
struct AddManagedCephClusters: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            ALTER TABLE ceph_clusters
                DROP CONSTRAINT ck_ceph_clusters_external,
                DROP CONSTRAINT ck_ceph_clusters_mon_endpoints,
                ALTER COLUMN keyring_secret_ref DROP NOT NULL,
                ADD COLUMN storage_controller_agent_id uuid REFERENCES agents(id) ON DELETE SET NULL,
                ADD COLUMN container_image text,
                ADD COLUMN cluster_network text,
                ADD COLUMN orchestrator_key text,
                ADD COLUMN bootstrapped_at timestamp with time zone,
                ADD COLUMN status_details jsonb,
                ADD COLUMN generation bigint NOT NULL DEFAULT 1,
                ADD COLUMN observed_generation bigint NOT NULL DEFAULT 0,
                ADD COLUMN convergence_phase text,
                ADD COLUMN last_error text,
                ADD COLUMN failed_generation bigint,
                ADD COLUMN last_error_at timestamp with time zone,
                ADD COLUMN convergence_deadline timestamp with time zone,
                ADD CONSTRAINT ck_ceph_clusters_ownership CHECK (
                    CASE WHEN managed THEN container_image IS NOT NULL AND keyring_secret_ref IS NULL
                    ELSE keyring_secret_ref IS NOT NULL AND storage_controller_agent_id IS NULL END),
                -- A managed cluster has no monitor before it is created.
                ADD CONSTRAINT ck_ceph_clusters_mon_endpoints CHECK (managed OR cardinality(mon_endpoints) > 0)
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE ceph_cluster_hosts (
                id uuid PRIMARY KEY,
                cluster_id uuid NOT NULL REFERENCES ceph_clusters(id) ON DELETE CASCADE,
                agent_id uuid NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
                hostname text NOT NULL,
                address text,
                network text,
                orchestrator_key text,
                last_error text,
                observed_at timestamp with time zone NOT NULL,
                CONSTRAINT uq_ceph_cluster_hosts UNIQUE (cluster_id, agent_id)
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("DROP TABLE ceph_cluster_hosts").run()
        // Fails when a managed cluster exists, which the older schema can't hold.
        try await sql.raw(
            """
            ALTER TABLE ceph_clusters
                DROP CONSTRAINT ck_ceph_clusters_ownership,
                DROP CONSTRAINT ck_ceph_clusters_mon_endpoints,
                ALTER COLUMN keyring_secret_ref SET NOT NULL,
                DROP COLUMN storage_controller_agent_id,
                DROP COLUMN container_image,
                DROP COLUMN cluster_network,
                DROP COLUMN orchestrator_key,
                DROP COLUMN bootstrapped_at,
                DROP COLUMN status_details,
                DROP COLUMN generation,
                DROP COLUMN observed_generation,
                DROP COLUMN convergence_phase,
                DROP COLUMN last_error,
                DROP COLUMN failed_generation,
                DROP COLUMN last_error_at,
                DROP COLUMN convergence_deadline,
                ADD CONSTRAINT ck_ceph_clusters_external CHECK (managed = FALSE),
                ADD CONSTRAINT ck_ceph_clusters_mon_endpoints CHECK (cardinality(mon_endpoints) > 0)
            """
        ).run()
    }
}
