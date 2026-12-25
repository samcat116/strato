import Fluent
import SQLKit

/// The hosts, disks and projects of a managed Ceph cluster, and what a look at an
/// external one led to (STR-158).
struct AddCephClusterMembership: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            ALTER TABLE ceph_clusters
                ADD COLUMN plan jsonb,
                ADD COLUMN contents jsonb,
                ADD COLUMN observation_error text
            """
        ).run()
        try await sql.raw(
            """
            ALTER TABLE ceph_cluster_hosts
                ADD COLUMN is_enrolled boolean NOT NULL DEFAULT FALSE,
                ADD COLUMN orchestrator_issue text
            """
        ).run()
        try await sql.raw("ALTER TABLE storage_devices ADD COLUMN stable_path text").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("ALTER TABLE storage_devices DROP COLUMN stable_path").run()
        try await sql.raw(
            "ALTER TABLE ceph_cluster_hosts DROP COLUMN is_enrolled, DROP COLUMN orchestrator_issue"
        ).run()
        try await sql.raw(
            "ALTER TABLE ceph_clusters DROP COLUMN plan, DROP COLUMN contents, DROP COLUMN observation_error"
        ).run()
    }
}
