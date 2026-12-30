import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Gives each explicitly supported generated mutation call one replay identity. This middleware is
/// outside authentication in the client chain, so a token-refresh replay keeps
/// the same key and body rather than becoming a second mutation.
struct IdempotencyKeyMiddleware: ClientMiddleware {
    private static let header = HTTPField.Name("Idempotency-Key")!

    // Keep automatic retries within the server's declared guarantee. Structural
    // tests compare this set with the shared OpenAPI IdempotencyKey parameters.
    // Explicit caller headers always pass through, including unsupported ones.
    static let supportedOperationIDs: Set<String> = [
        "createVM",
        "updateVM",
        "replaceVMGuestConfiguration",
        "deleteVM",
        "startVM",
        "retryVMPlacement",
        "attachVMNetworkInterface",
        "detachVMNetworkInterface",
        "retryVMNetworkInterfaceMutation",
        "stopVM",
        "restartVM",
        "pauseVM",
        "resumeVM",
        "createVMSnapshot",
        "deleteVMSnapshot",
        "restoreVMSnapshot",
        "createSandbox",
        "deleteSandbox",
        "startSandbox",
        "stopSandbox",
        "restartSandbox",
        "createSandboxSnapshot",
        "deleteSandboxSnapshot",
        "restoreSandboxSnapshot",
        "exportSandboxSnapshot",
        "forkSandboxSnapshot",
        "createVolume",
        "deleteVolume",
        "attachVolume",
        "detachVolume",
        "resizeVolume",
        "setVolumeIOLimits",
        "createVolumeSnapshot",
        "cloneVolume",
        "deleteVolumeSnapshot",
        "restoreVolumeSnapshot",
        "exportVolumeSnapshot",
        "allocateFloatingIP",
        "runVMCommand",
    ]

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next:
            @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (
                HTTPResponse, HTTPBody?
            )
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard Self.supportedOperationIDs.contains(operationID),
            ["POST", "PUT", "PATCH", "DELETE"].contains(request.method.rawValue)
        else {
            return try await next(request, body, baseURL)
        }
        var keyed = request
        if keyed.headerFields[Self.header] == nil {
            keyed.headerFields[Self.header] = UUID().uuidString
        }
        return try await next(keyed, body, baseURL)
    }
}

/// The generated Codable models omit nil properties. Preserve explicit clears
/// for the selected mutation only, before authentication buffers the replay.
struct ExplicitNullMiddleware: ClientMiddleware {
    let fields: [String]

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let nullable: [String]
        switch operationID {
        case "updateOrganizationMemberRole": nullable = ["role"]
        case "moveFolder": nullable = ["newParentOuId"]
        case "updateVM": nullable = ["balloonTarget"]
        case "updateAccessPolicy": nullable = ["description", "until", "when"]
        default: return try await next(request, body, baseURL)
        }
        let requested = nullable.filter(fields.contains)
        guard !requested.isEmpty, let body else { return try await next(request, body, baseURL) }
        let bytes = try await Data(collecting: body, upTo: URLSessionClientTransport.maxBodyBytes)
        guard var document = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw CLIError.config("Expected a JSON object for \(operationID).")
        }
        // Keep a non-nil user value intact when the command also permits null.
        let missing = requested.filter { document[$0] == nil }
        guard !missing.isEmpty else { return try await next(request, HTTPBody(bytes), baseURL) }
        for field in missing { document[field] = NSNull() }
        let data = try JSONSerialization.data(withJSONObject: document, options: .sortedKeys)
        var updated = request
        updated.headerFields[.contentLength] = String(data.count)
        return try await next(updated, HTTPBody(data), baseURL)
    }
}

/// Notices when the server says that an endpoint is going away (RFC 9745).
struct DeprecationMiddleware: ClientMiddleware {
    private static let header = HTTPField.Name("Deprecation")!
    let onDeprecated: @Sendable () -> Void

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, body) = try await next(request, body, baseURL)
        if response.headerFields[Self.header] != nil { onDeprecated() }
        return (response, body)
    }
}

/// Authorizes every request with the context's login and replays it after a 401,
/// with a new proof or after rotating the token pair.
struct AuthenticationMiddleware: ClientMiddleware {
    let session: CredentialSession

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        // `@concurrent` is explicit because this package enables
        // `NonisolatedNonsendingByDefault`, which would otherwise give the
        // parameter caller-isolated semantics the protocol does not declare.
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        // Buffered up front because an `HTTPBody` may only be iterated once and
        // the retry below needs to send the same bytes again.
        var bytes: [UInt8]?
        if let body {
            bytes = try await [UInt8](collecting: body, upTo: URLSessionClientTransport.maxBodyBytes)
        }

        let url = try URLSessionClientTransport.url(baseURL: baseURL, request: request)
        var attempts = try await AuthorizationAttempts(session: session)
        while true {
            var signed = request
            for (name, value) in try attempts.current.headers(method: request.method.rawValue, url: url) {
                guard let name = HTTPField.Name(name) else { continue }
                signed.headerFields[name] = value
            }
            let response = try await next(signed, bytes.map { HTTPBody($0) }, baseURL)
            let fields = response.0.headerFields
            guard
                try await attempts.shouldRepeat(
                    status: response.0.status.code, header: { HTTPField.Name($0).flatMap { fields[$0] } })
            else { return response }
        }
    }
}

/// Turns any non-2xx response into a `CLIError` before the generated code sees
/// it, so command bodies can read `.ok`/`.accepted` without a `switch` over
/// every documented failure. The device flow deliberately runs without this:
/// it dispatches on the OAuth error codes in a 400 body.
struct ErrorMappingMiddleware: ClientMiddleware {
    /// Error envelopes are a sentence; anything larger is a truncated excerpt.
    static let maxErrorBodyBytes = 64 * 1024

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        // `@concurrent` is explicit because this package enables
        // `NonisolatedNonsendingByDefault`, which would otherwise give the
        // parameter caller-isolated semantics the protocol does not declare.
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await next(request, body, baseURL)
        guard !(200..<300).contains(response.status.code) else { return (response, responseBody) }

        var payload = Data()
        if let responseBody {
            payload = try await Data(collecting: responseBody, upTo: Self.maxErrorBodyBytes)
        }
        throw CLIError.api(status: response.status.code, message: Self.message(from: payload))
    }

    /// Decodes Vapor's `{reason}` / generic `{error}` error bodies.
    static func message(from body: Data) -> String {
        struct VaporError: Decodable {
            struct Refusal: Decodable {
                let permission: String
            }
            let reason: String?
            let refusal: Refusal?
        }
        struct GenericError: Decodable {
            let error: String?
        }
        if let vapor = try? JSONDecoder().decode(VaporError.self, from: body), let reason = vapor.reason {
            // Most reasons name the permission themselves.
            guard let permission = vapor.refusal?.permission, !reason.contains(permission) else { return reason }
            return "\(reason) (needs \(permission))"
        }
        // Vapor's `{error: true, reason: ...}` uses a Bool `error`; only treat
        // a String `error` as a message (the OAuth error shape).
        if let generic = try? JSONDecoder().decode(GenericError.self, from: body), let message = generic.error {
            return message
        }
        return String(decoding: body.prefix(200), as: UTF8.self)
    }
}
