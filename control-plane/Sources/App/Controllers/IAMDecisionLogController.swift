import Fluent
import Foundation
import SQLKit
import Vapor

/// The decision-log read API (IAM phase 4, issue #481).
/// System-admin only: decision rows span organizations (a check names
/// whatever the caller touched), and this is an operator tool, not a
/// customer surface.
struct IAMDecisionLogController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let logs = routes.grouped("api", "iam", "decision-logs")
        logs.get(use: list)
        logs.get("summary", use: summary)
    }

    // MARK: - DTOs

    struct DecisionLogDTO: Content {
        let id: UUID
        let requestID: String?
        let path: String?
        let method: String?
        let subject: String
        /// What people call a machine principal. Absent for a person, whom the
        /// subject already identifies, and for a machine that is gone.
        let subjectName: String?
        let action: String?
        let nodeType: String?
        let nodeID: UUID?
        let organizationID: UUID?
        let decision: String
        let determiningPolicies: [String]
        let tier: String?
        let cedarErrors: String?
        let policyVersion: Int?
        let skippedConditionedBindings: Int?
        /// The credential the request arrived on (STR-115), so an audit can ask
        /// "everything this token did" of the log directly.
        let credentialType: String?
        let credentialID: UUID?
        let createdAt: Date?

        init(_ entry: IAMDecisionLog, subjectName: String? = nil) throws {
            self.id = try entry.requireID()
            self.requestID = entry.requestID
            self.path = entry.path
            self.method = entry.method
            self.subject = entry.subject
            self.subjectName = subjectName
            self.action = entry.action
            self.nodeType = entry.nodeType
            self.nodeID = entry.nodeID
            self.organizationID = entry.organizationID
            self.decision = entry.decision
            self.determiningPolicies = entry.determiningPolicies
            self.tier = entry.tier
            self.cedarErrors = entry.cedarErrors
            self.policyVersion = entry.policyVersion
            self.skippedConditionedBindings = entry.skippedConditionedBindings
            self.credentialType = entry.credentialType
            self.credentialID = entry.credentialID
            self.createdAt = entry.createdAt
        }
    }

    /// One decision bucket, grouped by canonical action, verdict, and tier.
    struct DecisionSummaryDTO: Content {
        let action: String?
        let decision: String
        let tier: String?
        let count: Int
    }

    // MARK: - Handlers

    /// Use the last row's id for an exact continuation. The legacy timestamp
    /// bound is still useful for querying a time range.
    func list(req: Request) async throws -> [DecisionLogDTO] {
        try await requireDecisionLogRead(req)

        let limit = try req.intQuery("limit", default: 100, in: 1...500)

        let query = IAMDecisionLog.query(on: req.db)
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .limit(limit)
        if let raw = req.query[String.self, at: "beforeId"] {
            guard req.query[String.self, at: "before"] == nil, let id = UUID(uuidString: raw),
                try await IAMDecisionLog.find(id, on: req.db) != nil
            else {
                throw Abort(.badRequest, reason: "Provide an existing beforeId without before")
            }
            // Compare both keys inside PostgreSQL to preserve the exact stored
            // timestamp even when many decisions share a second.
            query.filter(
                .sql(
                    embed: """
                        (created_at, id) < (SELECT created_at, id FROM iam_decision_logs WHERE id = \(bind: id))
                        """))
        } else if let before = try timestampQuery(req, "before") {
            query.filter(\.$createdAt < before)
        }

        let entries = try await query.all()
        let machines = entries.compactMap { IAMPrincipal(machineSubject: $0.subject) }
        let names = try await MachinePrincipalNames.names(of: machines, on: req.db)
        return try entries.map { entry in
            try DecisionLogDTO(entry, subjectName: IAMPrincipal(machineSubject: entry.subject).flatMap { names[$0] })
        }
    }

    /// `GET /api/iam/decision-logs/summary?sinceHours=24&limit=200` — the
    /// decision counts bucketed by canonical action, verdict, and tier,
    /// largest buckets first.
    ///
    /// Time-bounded on purpose. The log takes a row per authorization check,
    /// so an unbounded `GROUP BY` is a sequential scan over the whole retention
    /// window — the endpoint an operator refreshes most would be the one that
    /// pins the database. The `created_at` index bounds the scan instead.
    func summary(req: Request) async throws -> [DecisionSummaryDTO] {
        try await requireDecisionLogRead(req)

        guard let sql = req.db as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Decision-log summary requires an SQL database")
        }

        let sinceHours = try req.intQuery("sinceHours", default: 24, in: 1...(24 * 90))
        let limit = try req.intQuery("limit", default: 200, in: 1...1000)
        let since = Date().addingTimeInterval(-Double(sinceHours) * 3600)

        struct Row: Decodable {
            let action: String?
            let decision: String
            let tier: String?
            let count: Int
        }

        let rows = try await sql.raw(
            """
            SELECT action, decision, tier, COUNT(*) AS count
            FROM iam_decision_logs
            WHERE created_at >= \(bind: since)
            GROUP BY action, decision, tier
            ORDER BY count DESC
            LIMIT \(bind: limit)
            """
        ).all(decoding: Row.self)

        return rows.map {
            DecisionSummaryDTO(
                action: $0.action, decision: $0.decision, tier: $0.tier, count: $0.count
            )
        }
    }

    // MARK: - Query parsing

    /// An ISO8601 timestamp query parameter, or `nil` when absent.
    ///
    /// Parsed explicitly rather than through `req.query.get(Date.self)`:
    /// Vapor's URL-encoded form decoder defaults to `.secondsSince1970`, so an
    /// ISO8601 cursor — which is exactly what the JSON response hands back —
    /// would fail to decode and, under `try?`, silently drop the filter and
    /// return the same page forever.
    ///
    /// `ISO8601FormatStyle` rather than `ISO8601DateFormatter` because the
    /// latter is a non-`Sendable` class. Fractional seconds are tolerated on
    /// input even though responses never emit them.
    private func timestampQuery(_ req: Request, _ name: String) throws -> Date? {
        guard let raw: String = req.query[name], !raw.isEmpty else { return nil }
        if let date = try? Date(raw, strategy: Date.ISO8601FormatStyle()) {
            return date
        }
        if let date = try? Date(
            raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        {
            return date
        }
        throw Abort(
            .badRequest,
            reason: "Query parameter '\(name)' must be an ISO8601 timestamp (e.g. 2026-07-19T12:00:00Z)")
    }

    private func requireDecisionLogRead(_ req: Request) async throws {
        try await req.requirePlatformAction(
            "platform:readDecisions", "Decision logs require system administrator access")
    }
}
