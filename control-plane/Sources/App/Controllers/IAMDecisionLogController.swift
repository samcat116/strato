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

        /// Only the last entry of a non-final page carries a continuation.
        var nextCursor: String?

        init(_ entry: IAMDecisionLog) throws {
            self.id = try entry.requireID()
            self.requestID = entry.requestID
            self.path = entry.path
            self.method = entry.method
            self.subject = entry.subject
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

    /// Preserve the array response and the existing ISO8601 time filter.
    /// Pagination uses a separate keyset cursor because JSON dates lose subseconds.
    func list(req: Request) async throws -> [DecisionLogDTO] {
        try await requireDecisionLogRead(req)

        let limit = try req.intQuery("limit", default: 100, in: 1...500)
        let query = IAMDecisionLog.query(on: req.db)
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .limit(limit + 1)
        if let before = try timestampQuery(req, "before") {
            query.filter(\.$createdAt < before)
        }
        if let raw: String = req.query["cursor"] {
            let cursor = try ListCursor(decoding: raw)
            // PostgreSQL sorts nullable timestamps first in descending order.
            if cursor.createdMicros == Int64.max {
                query.filter(.sql(embed: "(created_at IS NOT NULL OR id < \(bind: cursor.id))"))
            } else {
                let seconds = Double(cursor.createdMicros) / 1_000_000
                query.filter(.sql(embed: "(created_at, id) < (to_timestamp(\(bind: seconds)), \(bind: cursor.id))"))
            }
        }

        let entries = try await query.all()
        var page = try entries.prefix(limit).map { try DecisionLogDTO($0) }
        if entries.count > limit, let last = page.last {
            let micros = last.createdAt.map { Int64(($0.timeIntervalSince1970 * 1_000_000).rounded()) }
            page[page.count - 1].nextCursor = ListCursor(createdMicros: micros ?? Int64.max, id: last.id).encoded
        }
        return page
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
