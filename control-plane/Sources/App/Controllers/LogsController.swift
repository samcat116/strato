import Foundation
import Vapor
import Fluent
import StratoShared

struct LogsController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let logs = routes.grouped("api", "vms", ":vmID", "logs")

        logs.get(use: getVMLogs)

        // Sandbox workload stdout/stderr, shipped by agents as `sandbox_log`
        // messages and stored in Loki (issue #423).
        let sandboxLogs = routes.grouped("api", "sandboxes", ":sandboxID", "logs")

        sandboxLogs.get(use: getSandboxLogs)
    }

    /// GET /api/vms/:vmID/logs
    /// Query logs for a specific VM from Loki
    @Sendable
    func getVMLogs(req: Request) async throws -> [LogEntry] {
        try await queryLogs(
            req: req, parameter: "vmID", invalidReason: "Invalid VM ID",
            authorize: { _ = try await req.authorizedVM($0, action: "vm:read") },
            query: { id, start, end, limit, direction in
                try await req.lokiService.queryVMLogs(
                    vmId: id, start: start, end: end, limit: limit, direction: direction)
            })
    }

    /// GET /api/sandboxes/:sandboxID/logs
    /// Query a sandbox's workload stdout/stderr from Loki (issue #423),
    /// mirroring the VM logs endpoint.
    ///
    /// `source=exec` returns what commands run in the sandbox read and printed
    /// instead (STR-320). That takes `sandbox:exec`: someone who may only look at
    /// a sandbox never saw this output before it was recorded.
    @Sendable
    func getSandboxLogs(req: Request) async throws -> [LogEntry] {
        _ = try req.auth.require(User.self)
        guard let id = req.parameters.get("sandboxID").flatMap(UUID.init(uuidString:)) else {
            throw Abort(.badRequest, reason: "Invalid sandbox ID")
        }
        let source: SandboxLogSource
        if let raw = req.query[String.self, at: "source"] {
            guard let parsed = SandboxLogSource(rawValue: raw) else {
                throw Abort(.badRequest, reason: "source must be 'workload' or 'exec'")
            }
            source = parsed
        } else {
            source = .workload
        }
        var sessionID: UUID?
        if let raw = req.query[String.self, at: "sessionId"] {
            guard source == .exec, let parsed = UUID(uuidString: raw) else {
                throw Abort(.badRequest, reason: "sessionId must be a UUID, and needs source=exec")
            }
            sessionID = parsed
        }
        _ = try await req.authorizedSandbox(id, action: "sandbox:read")
        if source == .exec { _ = try await req.authorizedSandbox(id, action: "sandbox:exec") }
        let queryID = UUID()
        try await SandboxActivityService.admitLogQuery(id: id, queryID: queryID, on: req.db)
        do {
            let result = try await queryLogs(
                req: req, parameter: "sandboxID", invalidReason: "Invalid sandbox ID",
                authorize: { _ in },
                query: { [sessionID] _, start, end, limit, direction in
                    try await req.lokiService.querySandboxLogs(
                        sandboxId: id.uuidString, source: source, sessionID: sessionID, start: start, end: end,
                        limit: limit, direction: direction)
                })
            try await SandboxActivityService.end(id: id, sessionID: queryID, on: req.db)
            return result
        } catch {
            // If shutdown/DB failure prevents the terminal release, the durable
            // active lease remains unknown and protective across replica restart.
            try? await SandboxActivityService.end(id: id, sessionID: queryID, on: req.db)
            throw error
        }
    }

    private func queryLogs(
        req: Request,
        parameter: String,
        invalidReason: String,
        authorize: @Sendable (UUID) async throws -> Void,
        query: @Sendable (String, Date?, Date?, Int, QueryDirection) async throws -> [LogEntry]
    ) async throws -> [LogEntry] {
        _ = try req.auth.require(User.self)

        guard let idString = req.parameters.get(parameter),
            let id = UUID(uuidString: idString)
        else {
            throw Abort(.badRequest, reason: invalidReason)
        }
        try await authorize(id)

        // Check if Loki is enabled
        guard req.application.lokiEnabled else {
            req.logger.warning("Loki not configured, returning empty logs")
            return []
        }

        let limit = try req.intQuery("limit", default: 100, in: 1...LokiService.maxQueryEntries)
        let directionStr = req.query[String.self, at: "direction"] ?? "backward"
        let direction = QueryDirection(rawValue: directionStr) ?? .backward
        let (start, end) = (try time("start"), try time("end"))

        func time(_ name: String) throws -> Date? {
            guard let time = req.query[Double.self, at: name] else { return nil }
            guard LokiService.queryableTime.contains(time) else {
                throw Abort(.badRequest, reason: "'\(name)' must be a Unix timestamp in seconds")
            }
            return Date(timeIntervalSince1970: time)
        }

        do {
            return try await query(idString, start, end, limit, direction)
        } catch {
            req.logger.error("Failed to query Loki: \(error)")
            throw Abort(.serviceUnavailable, reason: "Failed to query logs: \(error.localizedDescription)")
        }
    }
}
