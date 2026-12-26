import Fluent
import SQLKit

/// Partial indexes for the predicates the maintenance loop evaluates on every
/// replica every tick.
///
/// The stuck-convergence, snapshot-retention and steady-state-divergence
/// sweeps each ask for the handful of rows that need attention, but nothing
/// indexed what they filter on, so each tick read every VM, sandbox, volume,
/// snapshot, network and security group. Each index here holds only the rows
/// its sweep can return — a deadline that is set, an expiry that is set, a
/// workload at rest in the wrong state — so it stays small and costs a write
/// only when a row enters or leaves that state.
///
/// Built `CONCURRENTLY`, outside a transaction, so the tables stay writable
/// while an existing deployment upgrades.
struct AddSweepPredicateIndexes: AsyncMigration, UntransactedMigration {
    private struct Index {
        let name: String
        let table: String
        let column: String
        let predicate: String
    }

    private struct IndexState: Decodable {
        let isValid: Bool
    }

    private static let convergingTables = [
        "vms", "sandboxes", "volumes", "volume_snapshots", "vm_snapshots", "sandbox_snapshots",
        "logical_networks", "security_groups",
    ]

    private static let expiringTables = ["volume_snapshots", "vm_snapshots", "sandbox_snapshots"]

    // Frozen copies of the sweep's predicates as they stood when this
    // migration was written. A later change to the sweep needs a new
    // migration, not an edit here.
    private static let indexes: [Index] =
        convergingTables.map {
            Index(
                name: "idx_\($0)_convergence_deadline", table: $0, column: "convergence_deadline",
                predicate: "convergence_deadline IS NOT NULL")
        }
        + expiringTables.map {
            Index(
                name: "idx_\($0)_expires_at", table: $0, column: "expires_at",
                predicate: "expires_at IS NOT NULL")
        }
        + [
            Index(
                name: "idx_vms_resting_divergence", table: "vms", column: "id",
                predicate: """
                    convergence_deadline IS NULL
                    AND desired_status <> 'Absent'
                    AND observed_generation >= generation
                    AND NOT (
                          (desired_status = 'Running' AND status = 'Running')
                       OR (desired_status = 'Paused' AND status = 'Paused')
                       OR (desired_status = 'Shutdown' AND status IN ('Shutdown', 'Created'))
                    )
                    """),
            Index(
                name: "idx_sandboxes_resting_divergence", table: "sandboxes", column: "id",
                predicate: """
                    convergence_deadline IS NULL
                    AND desired_status <> 'Absent'
                    AND observed_generation >= generation
                    AND NOT (
                          (desired_status = 'Running' AND status IN ('Running', 'Exited'))
                       OR (desired_status = 'Stopped' AND status IN ('Stopped', 'Exited'))
                    )
                    """),
        ]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddSweepPredicateIndexes requires SQLKit")
        }
        for index in Self.indexes {
            // A cancelled CREATE INDEX CONCURRENTLY leaves an invalid index
            // behind, and IF NOT EXISTS would accept it forever. Remove it so
            // a retry of this unlogged migration rebuilds it.
            if try await indexState(named: index.name, on: sql)?.isValid == false {
                try await sql.raw("DROP INDEX CONCURRENTLY \(ident: index.name)").run()
            }
            try await sql.raw(
                """
                CREATE INDEX CONCURRENTLY IF NOT EXISTS \(ident: index.name)
                ON \(ident: index.table) (\(ident: index.column))
                WHERE \(unsafeRaw: index.predicate)
                """
            ).run()
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddSweepPredicateIndexes requires SQLKit")
        }
        for index in Self.indexes.reversed() {
            try await sql.raw("DROP INDEX CONCURRENTLY IF EXISTS \(ident: index.name)").run()
        }
    }

    private func indexState(named name: String, on sql: any SQLDatabase) async throws -> IndexState? {
        try await sql.raw(
            """
            SELECT index.indisvalid AS "isValid"
            FROM pg_index AS index
            JOIN pg_class AS relation ON relation.oid = index.indexrelid
            JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
            WHERE namespace.nspname = 'public'
              AND relation.relname = \(bind: name)
            """
        ).first(decoding: IndexState.self)
    }
}
