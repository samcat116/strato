import Fluent
import SQLKit

/// Rebuilds `idx_sandboxes_resting_divergence` for a sweep that knows the
/// Suspended state (STR-579).
///
/// The first version of the index left it out, like the sweep did, so every
/// suspended sandbox counted as diverged. The sweep's corrected predicate
/// still implies the old index's, so this only keeps suspended sandboxes out
/// of an index that is meant to hold the few rows in the wrong state.
///
/// Built `CONCURRENTLY`, outside a transaction, like the index it replaces.
/// Until the new one is there, the sweep reads the table.
struct CountSuspendedSandboxesAsConverged: AsyncMigration, UntransactedMigration {
    private static let index = "idx_sandboxes_resting_divergence"

    // Frozen copy of `AgentMaintenanceLoop.sandboxRestingDivergenceSQL`. A
    // later change to the sweep needs a new migration, not an edit here.
    private static let predicate = """
        convergence_deadline IS NULL
        AND desired_status <> 'Absent'
        AND observed_generation >= generation
        AND NOT (
              (desired_status = 'Running' AND status IN ('Running', 'Exited'))
           OR (desired_status = 'Stopped' AND status IN ('Stopped', 'Exited'))
           OR (desired_status = 'Suspended' AND status = 'Suspended')
        )
        """

    /// The predicate that `AddSweepPredicateIndexes` built the index with.
    private static let previousPredicate = """
        convergence_deadline IS NULL
        AND desired_status <> 'Absent'
        AND observed_generation >= generation
        AND NOT (
              (desired_status = 'Running' AND status IN ('Running', 'Exited'))
           OR (desired_status = 'Stopped' AND status IN ('Stopped', 'Exited'))
        )
        """

    func prepare(on database: any Database) async throws {
        try await rebuild(where: Self.predicate, on: database)
    }

    func revert(on database: any Database) async throws {
        try await rebuild(where: Self.previousPredicate, on: database)
    }

    /// Always drops first: the index has the same name before and after, and an
    /// interrupted concurrent build leaves an invalid one behind.
    private func rebuild(where predicate: String, on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("CountSuspendedSandboxesAsConverged requires SQLKit")
        }
        try await sql.raw("DROP INDEX CONCURRENTLY IF EXISTS \(ident: Self.index)").run()
        try await sql.raw(
            """
            CREATE INDEX CONCURRENTLY \(ident: Self.index) ON sandboxes (id)
            WHERE \(unsafeRaw: predicate)
            """
        ).run()
    }
}
