import AsyncHTTPClient
import Foundation
import NIOCore
import Vapor
import StratoShared

/// Service for pushing and querying VM logs from Loki
actor LokiService {
    private let app: Application
    static let maxQueryResponseBytes = 10 * 1024 * 1024
    /// Most entries a caller can ask for at once.
    static let maxQueryEntries = 1000
    /// Loki push/query endpoint, or `nil` when `LOKI_ENDPOINT` is unset (Loki not deployed).
    let lokiEndpoint: String?
    private let httpClient: HTTPClient

    init(app: Application) {
        self.app = app
        self.lokiEndpoint = app.controlPlaneConfiguration.string(.lokiEndpoint)
        self.httpClient = app.http.client.shared
    }

    // MARK: - Push Logs to Loki

    /// Group by the complete Loki label set while retaining arrival order in
    /// each stream. Labels such as level/source/operation are stream identity.
    nonisolated static func vmBatch(_ messages: [VMLogMessage]) throws -> LokiPushRequest {
        try batch(
            messages.map { message in
                (
                    [
                        "service_name": "strato-agent",
                        "vm_id": message.vmID,
                        "level": message.level.protocolValue,
                        "source": message.source.protocolValue,
                        "event_type": message.eventType.protocolValue,
                        "operation": message.hasOperation ? message.operation : "",
                    ].filter { !$0.value.isEmpty },
                    message.timestamp.date, message.message
                )
            })
    }

    nonisolated static func sandboxBatch(_ messages: [SandboxLogMessage]) throws -> LokiPushRequest {
        try batch(
            messages.map { message in
                (
                    [
                        "service_name": "strato-agent",
                        "sandbox_id": message.sandboxID,
                        "stream": message.stream,
                        "source": "workload",
                    ].filter { !$0.value.isEmpty },
                    message.timestamp.date, message.message
                )
            })
    }

    /// The session id travels inside the line, in the format Loki's `unpack`
    /// reads. As a label it would open new streams for every command, and Loki
    /// limits how many are active.
    nonisolated static func sandboxExecBatch(_ lines: [SandboxExecLogLine]) throws -> LokiPushRequest {
        struct Packed: Encodable {
            let _entry: String
            let session_id: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try batch(
            lines.map { line in
                let packed = try encoder.encode(Packed(_entry: line.text, session_id: line.sessionID))
                return (
                    [
                        "service_name": "strato-agent", "sandbox_id": line.sandboxID, "stream": line.stream,
                        "source": SandboxLogSource.exec.rawValue,
                    ],
                    line.timestamp, String(decoding: packed, as: UTF8.self)
                )
            })
    }

    private nonisolated static func batch(_ lines: [([String: String], Date, String)]) throws -> LokiPushRequest {
        var streams: [LokiStream] = []
        for (labels, timestamp, message) in lines {
            let nanos = timestamp.timeIntervalSince1970 * 1_000_000_000
            guard nanos.isFinite, nanos >= Double(Int64.min), nanos < Double(Int64.max) else {
                throw LokiError.pushFailed("Invalid timestamp")
            }
            let value = [String(Int64(nanos)), message]
            if let index = streams.firstIndex(where: { $0.stream == labels }) {
                streams[index].values.append(value)
            } else {
                streams.append(LokiStream(stream: labels, values: [value]))
            }
        }
        return LokiPushRequest(streams: streams)
    }

    func pushLogs(_ messages: [VMLogMessage]) async throws {
        try await push(Self.vmBatch(messages))
    }

    func pushSandboxLogs(_ messages: [SandboxLogMessage]) async throws {
        try await push(Self.sandboxBatch(messages))
    }

    func pushSandboxExecLogs(_ lines: [SandboxExecLogLine]) async throws {
        try await push(Self.sandboxExecBatch(lines))
    }

    /// Failures reach the ingestor's circuit breaker. Do not log per line or
    /// retry here: this is lossy telemetry and a slow dependency must not hold
    /// the control-plane drain indefinitely.
    private func push(_ batch: LokiPushRequest) async throws {
        guard let lokiEndpoint, !batch.streams.isEmpty else { return }
        let body = try JSONEncoder().encode(batch)
        var request = HTTPClientRequest(url: "\(lokiEndpoint)/loki/api/v1/push")
        request.method = .POST
        request.headers.add(name: "Content-Type", value: "application/json")
        request.body = .bytes(ByteBuffer(data: body))
        let httpClient = self.httpClient
        let requestToSend = request
        // AsyncHTTPClient's execute deadline ends when response headers arrive.
        // Keep a deadline around body consumption too: a trickling/missing body
        // must release the serial worker and trip its outage gate. Cancellation
        // of the body iterator cancels the underlying HTTP transaction.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let response = try await httpClient.execute(requestToSend, timeout: .seconds(2))
                guard (200..<300).contains(Int(response.status.code)) else {
                    throw LokiError.pushFailed("HTTP \(response.status.code)")
                }
                // Consume small replies for connection reuse, with a hard cap.
                _ = try await response.body.collect(upTo: 64 * 1024)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw HTTPClientError.deadlineExceeded
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    // MARK: - Query Logs from Loki

    /// Query logs for a specific VM
    func queryVMLogs(
        vmId: String,
        start: Date? = nil,
        end: Date? = nil,
        limit: Int = 100,
        direction: QueryDirection = .backward
    ) async throws -> [LogEntry] {
        let query = buildLogQLQuery(vmId: vmId)
        return try await executeQuery(
            query: query,
            start: start,
            end: end,
            limit: limit,
            direction: direction
        )
    }

    /// Query one kind of logs for a specific sandbox (issue #423).
    /// `sessionID` narrows exec logs to one command.
    func querySandboxLogs(
        sandboxId: String,
        source: SandboxLogSource = .workload,
        sessionID: UUID? = nil,
        start: Date? = nil,
        end: Date? = nil,
        limit: Int = 100,
        direction: QueryDirection = .backward
    ) async throws -> [LogEntry] {
        var query = "{sandbox_id=\"\(sandboxId)\", source=\"\(source.rawValue)\"}"
        if source == .exec {
            // The text filter runs before the lines are parsed.
            if let sessionID { query += " |= `\(sessionID.uuidString)`" }
            query += " | unpack"
            if let sessionID { query += " | session_id=`\(sessionID.uuidString)`" }
        }
        return try await executeQuery(
            query: query,
            start: start,
            end: end,
            limit: limit,
            direction: direction
        )
    }

    private func buildLogQLQuery(vmId: String) -> String {
        return "{vm_id=\"\(vmId)\"}"
    }

    /// What a caller can ask for, as Unix time. Loki's nanoseconds end in 2262.
    static let queryableTime: ClosedRange<TimeInterval> = 0...9_000_000_000

    /// The range to ask Loki for, the last 24 hours by default. Loki leaves out
    /// its upper bound. Ours includes the entry whose `unixTime` it is, so that
    /// a caller can continue from there, and a whole number of seconds includes
    /// that second, because `LogEntry.timestamp` has no fraction.
    nonisolated static func nanosecondRange(start: Date?, end: Date?, now: Date = Date()) -> Range<Int64> {
        // A Unix time with a fraction is up to half a microsecond off as a Double.
        let tolerance: Int64 = 1_000
        func split(_ date: Date) -> (nanoseconds: Int64, isWhole: Bool) {
            let time = min(max(date.timeIntervalSince1970, queryableTime.lowerBound), queryableTime.upperBound)
            return (Int64(time * 1_000_000_000), time == time.rounded(.down))
        }
        let last = split(end ?? now.addingTimeInterval(1))
        let first = split(start ?? (end ?? now).addingTimeInterval(-86400))
        // Loki reads a number of up to ten digits as seconds.
        let lower = max(first.isWhole ? first.nanoseconds : first.nanoseconds - tolerance, 10_000_000_000)
        return lower..<max(lower, last.nanoseconds + (last.isWhole ? 1_000_000_000 : tolerance))
    }

    private func executeQuery(
        query: String,
        start: Date?,
        end: Date?,
        limit: Int,
        direction: QueryDirection
    ) async throws -> [LogEntry] {
        guard let lokiEndpoint else {
            throw LokiError.notConfigured
        }

        var urlComponents = URLComponents(string: "\(lokiEndpoint)/loki/api/v1/query_range")!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "direction", value: direction.rawValue),
        ]

        let range = Self.nanosecondRange(start: start, end: end)
        queryItems.append(URLQueryItem(name: "start", value: String(range.lowerBound)))
        queryItems.append(URLQueryItem(name: "end", value: String(range.upperBound)))

        urlComponents.queryItems = queryItems

        guard let url = urlComponents.url else {
            throw LokiError.invalidURL
        }

        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = .GET

        let response = try await httpClient.execute(request, timeout: .seconds(30))

        guard response.status == .ok else {
            throw LokiError.queryFailed("HTTP \(response.status.code)")
        }

        let body = try await response.body.collect(upTo: Self.maxQueryResponseBytes)
        let decoder = JSONDecoder()
        let lokiResponse = try decoder.decode(LokiQueryResponse.self, from: body)

        return lokiResponse.entries(direction)
    }
}

// MARK: - Supporting Types

/// Which of a sandbox's logs: its workload's, or those of commands run in it.
enum SandboxLogSource: String, Sendable {
    case workload
    case exec
}

enum QueryDirection: String, CaseIterable {
    case forward = "forward"
    case backward = "backward"
}

struct LogEntry: Content {
    /// Encoded in whole seconds.
    let timestamp: Date
    /// The same time with its fraction, to continue a query from this entry.
    /// Never a whole number.
    let unixTime: Double
    let message: String
    let labels: [String: String]
}

enum LokiError: Error, LocalizedError {
    case invalidURL
    case notConfigured
    case queryFailed(String)
    case pushFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Loki URL"
        case .notConfigured:
            return "Loki is not configured (LOKI_ENDPOINT unset)"
        case .pushFailed(let reason):
            return "Loki push failed: \(reason)"
        case .queryFailed(let reason):
            return "Loki query failed: \(reason)"
        }
    }
}

// MARK: - Loki API Types

struct LokiPushRequest: Encodable {
    let streams: [LokiStream]
}

struct LokiStream: Codable {
    let stream: [String: String]
    var values: [[String]]
}

struct LokiQueryResponse: Codable {
    let status: String
    let data: LokiData
}

extension LokiQueryResponse {
    /// All lines in the direction of the query. Loki orders only those that
    /// have the same labels, so stdout and stderr arrive one after the other.
    func entries(_ direction: QueryDirection) -> [LogEntry] {
        let lines = data.result.flatMap { stream in
            // The first value is the time in nanoseconds, the second the line.
            stream.values.map { (nanoseconds: UInt64($0[0]) ?? 0, message: $0[1], labels: stream.stream) }
        }
        let sorted = lines.sorted {
            direction == .forward ? $0.nanoseconds < $1.nanoseconds : $0.nanoseconds > $1.nanoseconds
        }
        return sorted.map {
            var unixTime = Double($0.nanoseconds) / 1_000_000_000
            // As a query's bound, a whole number would stand for its whole
            // second instead of this entry. The difference is a fraction of a
            // microsecond, which `nanosecondRange` tolerates.
            if unixTime == unixTime.rounded(.down) { unixTime = unixTime.nextUp }
            return LogEntry(
                timestamp: Date(timeIntervalSince1970: unixTime), unixTime: unixTime,
                message: $0.message, labels: $0.labels)
        }
    }
}

struct LokiData: Codable {
    let resultType: String
    let result: [LokiStreamResult]
}

struct LokiStreamResult: Codable {
    let stream: [String: String]
    let values: [[String]]
}

// MARK: - Application Extension

extension Application {
    private struct LokiServiceKey: StorageKey, LockKey {
        typealias Value = LokiService
    }

    var lokiService: LokiService {
        get {
            lazyService(LokiServiceKey.self) { LokiService(app: self) }
        }
    }

    /// Check if Loki is enabled (endpoint configured)
    var lokiEnabled: Bool {
        lokiService.lokiEndpoint != nil
    }
}

// MARK: - Request Extension

extension Request {
    var lokiService: LokiService {
        application.lokiService
    }
}
