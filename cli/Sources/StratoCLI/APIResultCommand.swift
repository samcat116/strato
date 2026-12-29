import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Commands with one generated JSON result share connection, error and output handling.
protocol APIResultCommand: AsyncParsableCommand {
    associatedtype Value: Encodable
    var global: GlobalOptions { get }
    var requiredNullableIDs: [String] { get }
    var tableColumns: [String]? { get }
    func request(_ client: any APIProtocol) async throws -> Value
}

extension APIResultCommand {
    var requiredNullableIDs: [String] { [] }
    var tableColumns: [String]? { nil }

    func run() async throws { try await printResult() }

    func printResult() async throws {
        try await runHandlingCLIErrors {
            let client = try CLIEnvironment.resolve(global).makeClient(explicitNulls: requiredNullableIDs)
            let value = try await request(client)
            switch global.output {
            case .json: print(try renderJSON(value))
            case .table: print(try resourceTable(value, columns: tableColumns).render())
            }
        }
    }
}

/// Commands for roles, guardrails and custom policies, which policies replace
/// (#2009, #2011). Each run says so, on standard error so that scripts still read
/// clean output.
protocol SupersededByPolicies: APIResultCommand {}

let supersededByPolicies = "'strato policy' replaces this command, which a later release removes."

extension SupersededByPolicies {
    func run() async throws {
        FileHandle.standardError.write(Data("Note: \(supersededByPolicies)\n".utf8))
        try await printResult()
    }
}

/// Use a vertical table for details and a compact set of identifying fields for collections.
func resourceTable(_ value: some Encodable, columns: [String]? = nil) throws -> TextTable {
    // Preserve the API envelopes in JSON. Tables show one row per item and
    // leave full policy documents to the detail commands.
    switch value {
    case let list as Components.Schemas.IAMRoleListResponse:
        return try resourceTable(list.roles, columns: ["id", "name", "ownerType", "ownerId", "managed"])
    case let list as Components.Schemas.IAMPolicyListResponse:
        return try resourceTable(list.policies, columns: ["id", "name", "effect", "enabled", "ownerType", "ownerId"])
    case let list as Components.Schemas.IAMGuardrailListResponse:
        return try resourceTable(list.guardrails, columns: ["id", "name", "effect", "shape", "enabled"])
    default:
        break
    }
    let json = try JSONSerialization.jsonObject(with: Data(renderJSONLine(value).utf8), options: .fragmentsAllowed)
    func cell(_ value: Any?) throws -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        return String(
            decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
            as: UTF8.self)
    }
    if let rows = json as? [[String: Any]] {
        let keys = Set(rows.flatMap { $0.keys })
        let preferred = [
            "id", "name", "kind", "type", "status", "address", "ipAddress", "userId", "userID", "role",
            "eventType", "resourceId", "resourceID", "createdAt", "error",
        ].filter(keys.contains)
        let headers = columns ?? (preferred + keys.subtracting(preferred).sorted().prefix(max(0, 6 - preferred.count)))
        var table = TextTable(headers: headers.isEmpty ? ["No results"] : headers)
        for row in rows {
            // "usage.bytes" is a field of a field.
            table.addRow(
                try headers.map { header in
                    try cell(header.split(separator: ".").reduce(row) { ($0 as? [String: Any])?[String($1)] })
                })
        }
        return table
    }
    var table = TextTable(headers: ["field", "value"])
    let fields = json as? [String: Any] ?? ["result": json]
    for key in fields.keys.sorted() { table.addRow([key, try cell(fields[key])]) }
    return table
}

/// Decode a request document into the operation's actual generated schema before sending.
func requestDocument<T: Codable>(
    _ file: String, requiredNullableIDs: [String] = [], optionalNullableIDs: [String] = []
) throws -> T {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
    defer { try? handle.close() }
    let maximum = 8 * 1024 * 1024
    let bytes = try handle.read(upToCount: maximum + 1) ?? Data()
    guard bytes.count <= maximum else { throw CLIError.config("Request exceeds 8 MiB.") }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    do {
        // Generated optional properties conflate a missing key with explicit null.
        // Verify intent and exempt only known null IDs from the round-trip check.
        guard var original = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw CLIError.config("Expected a JSON object in '\(file)'.")
        }
        let result = try decoder.decode(T.self, from: bytes)
        guard let encoded = try JSONSerialization.jsonObject(with: Data(renderJSONLine(result).utf8)) as? [String: Any]
        else { throw CLIError.config("Expected a JSON object for \(T.self).") }

        for key in requiredNullableIDs + optionalNullableIDs.filter({ original[$0] != nil }) {
            guard let value = original[key] else {
                throw CLIError.config("Missing required field '\(key)'. Supply a UUID or explicit null.")
            }
            // JSONDecoder and JSONSerialization may choose different occurrences of a
            // duplicate key. Never turn a requested null into a grant, or vice versa.
            if value is NSNull {
                guard encoded[key] == nil else { throw CLIError.config("Ambiguous value for '\(key)'.") }
                original.removeValue(forKey: key)
            } else {
                guard let id = value as? String, UUID(uuidString: id) != nil, id == encoded[key] as? String else {
                    throw CLIError.config("Expected a single UUID or null for '\(key)'.")
                }
            }
        }
        // Codable silently discards unknown keys. Do not submit a partial edit after a typo.
        try checkFields(original, against: encoded)
        return result
    } catch let error as CLIError {
        throw error
    } catch {
        throw CLIError.config("Expected a valid \(T.self) JSON document in '\(file)'.")
    }
}

private func checkFields(_ original: Any, against encoded: Any, path: String = "") throws {
    if let fields = original as? [String: Any], let output = encoded as? [String: Any] {
        for key in fields.keys.sorted() {
            let name = path.isEmpty ? key : "\(path).\(key)"
            guard let value = output[key] else {
                throw CLIError.config("Unsupported or omitted field: \(name)")
            }
            if let field = fields[key] { try checkFields(field, against: value, path: name) }
        }
    } else if let items = original as? [Any], let output = encoded as? [Any] {
        guard items.count == output.count else { throw CLIError.config("Omitted items in \(path).") }
        for index in items.indices {
            try checkFields(items[index], against: output[index], path: "\(path)[\(index)]")
        }
    }
}
