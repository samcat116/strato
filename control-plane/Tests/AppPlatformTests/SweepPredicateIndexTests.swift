import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

/// A partial index is only used while the query's clauses still imply the
/// index's predicate, and nothing fails when they stop: the sweep quietly goes
/// back to reading the whole table. These ask the planner directly.
@Suite("Sweep predicate indexes", .postgresFixture)
struct SweepPredicateIndexTests {
    private struct PlanLine: Decodable {
        let line: String

        enum CodingKeys: String, CodingKey {
            case line = "QUERY PLAN"
        }
    }

    /// The plan Postgres picks once a sequential scan is priced out, which is
    /// what a large table does to it. On the empty test tables the planner
    /// would otherwise scan whatever indexes exist.
    private func plan(for query: SQLQueryString, on app: Application) async throws -> String {
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("SET LOCAL enable_seqscan = off").run()
            let lines = try await sql.raw("EXPLAIN \(query)").all(decoding: PlanLine.self)
            return lines.map(\.line).joined(separator: "\n")
        }
    }

    @Test(
        "The stuck-convergence sweep reads only rows with a deadline",
        arguments: [
            "vms", "sandboxes", "volumes", "volume_snapshots", "vm_snapshots", "sandbox_snapshots",
            "logical_networks", "security_groups",
        ])
    func convergenceDeadline(table: String) async throws {
        try await withTestApp { app in
            let plan = try await self.plan(
                for: "SELECT * FROM \(ident: table) WHERE convergence_deadline <= \(bind: Date())", on: app)
            #expect(plan.contains("idx_\(table)_convergence_deadline"), "\(plan)")
        }
    }

    @Test(
        "Snapshot retention reads only rows with an expiry",
        arguments: ["volume_snapshots", "vm_snapshots", "sandbox_snapshots"])
    func snapshotExpiry(table: String) async throws {
        try await withTestApp { app in
            let plan = try await self.plan(
                for: """
                    SELECT * FROM \(ident: table)
                    WHERE expires_at <= \(bind: Date()) AND desired_status <> \(bind: "Absent")
                    """, on: app)
            #expect(plan.contains("idx_\(table)_expires_at"), "\(plan)")
        }
    }

    @Test("The divergence sweep's own predicates are the ones the partial indexes cover")
    func restingDivergence() async throws {
        try await withTestApp { app in
            let cutoff = Date()
            let vmPlan = try await self.plan(
                for: """
                    SELECT id FROM vms
                    WHERE \(unsafeRaw: AgentMaintenanceLoop.vmRestingDivergenceSQL)
                      AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
                    """, on: app)
            #expect(vmPlan.contains("idx_vms_resting_divergence"), "\(vmPlan)")

            let sandboxPlan = try await self.plan(
                for: """
                    SELECT id FROM sandboxes
                    WHERE \(unsafeRaw: AgentMaintenanceLoop.sandboxRestingDivergenceSQL)
                      AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
                    """, on: app)
            #expect(sandboxPlan.contains("idx_sandboxes_resting_divergence"), "\(sandboxPlan)")
        }
    }
}
