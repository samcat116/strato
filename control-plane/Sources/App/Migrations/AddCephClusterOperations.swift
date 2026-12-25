import Fluent
import SQLKit

/// Hosts that an operator takes out of a managed Ceph cluster, and disks that
/// were given up as broken (STR-159).
struct AddCephClusterOperations: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("ALTER TABLE ceph_cluster_hosts ADD COLUMN departure text").run()
        try await sql.raw("ALTER TABLE storage_devices ADD COLUMN failed_at timestamptz").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("ALTER TABLE storage_devices DROP COLUMN failed_at").run()
        try await sql.raw("ALTER TABLE ceph_cluster_hosts DROP COLUMN departure").run()
    }
}
