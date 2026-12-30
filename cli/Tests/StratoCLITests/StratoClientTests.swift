import Foundation
import HTTPTypes
import OpenAPIRuntime
import StratoAPIClient
import Synchronization
import Testing

@testable import StratoCLICore

/// The generated client plus the CLI's middlewares: bearer auth with
/// refresh-on-401, and non-2xx responses mapped to `CLIError`.
@Suite("StratoClient")
struct StratoClientTests {
    let baseURL = URL(string: "https://strato.example.com")!

    static let operationID = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"
    static let operationJSON = """
        {"id": "\(operationID)", "resourceKind": "virtual_machine",
         "resourceId": "\(operationID)", "kind": "boot", "status": "succeeded"}
        """
    static let tokenJSON = """
        {"access_token": "st_new", "token_type": "Bearer", "expires_in": 3600,
         "refresh_token": "rt_new"}
        """

    private func makeClient(
        transport: MockTransport, directory: URL, expiresAt: Date? = nil
    ) throws -> any APIProtocol {
        let store = CredentialStore(directory: directory)
        try store.store(
            StoredCredentials(accessToken: "st_old", refreshToken: "rt_old", expiresAt: expiresAt),
            for: "test")
        return StratoClient.authenticatedSession(
            serverURL: baseURL, contextName: "test", credentialStore: store, transport: transport
        ).client
    }

    @Test("Mutation middleware generates one key and preserves an explicit caller key")
    func testMutationIdempotencyKey() async throws {
        let header = HTTPField.Name("Idempotency-Key")!
        let captured = Mutex<[HTTPRequest]>([])
        let middleware = IdempotencyKeyMiddleware()
        let next:
            @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (
                HTTPResponse, HTTPBody?
            ) = { request, _, _ in
                captured.withLock { $0.append(request) }
                return (HTTPResponse(status: .accepted), nil)
            }

        _ = try await middleware.intercept(
            HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/api/vms"),
            body: HTTPBody(Data(#"{"name":"db"}"#.utf8)),
            baseURL: baseURL,
            operationID: "createVM",
            next: next)

        var explicit = HTTPRequest(
            method: .delete, scheme: nil, authority: nil, path: "/api/vms/one")
        explicit.headerFields[header] = "command-invocation-key"
        _ = try await middleware.intercept(
            explicit,
            body: nil,
            baseURL: baseURL,
            operationID: "deleteVM",
            next: next)

        _ = try await middleware.intercept(
            HTTPRequest(method: .put, scheme: nil, authority: nil, path: "/api/vms/one/guest-config"),
            body: HTTPBody(Data(#"{"guestConfig":null}"#.utf8)),
            baseURL: baseURL,
            operationID: "replaceVMGuestConfiguration",
            next: next)

        let requests = captured.withLock { $0 }
        #expect(UUID(uuidString: requests[0].headerFields[header] ?? "") != nil)
        #expect(requests[1].headerFields[header] == "command-invocation-key")
        #expect(UUID(uuidString: requests[2].headerFields[header] ?? "") != nil)
    }

    @Test("automatic keyed operation inventory agrees with OpenAPI declarations")
    func supportedIdempotencyOperationsMatchSpec() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let yaml = try String(
            contentsOf: root.appendingPathComponent("control-plane/Sources/App/openapi.yaml"), encoding: .utf8)
        var operation = ""
        var declared: Set<String> = []
        for line in yaml.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("operationId:") {
                operation = trimmed.dropFirst("operationId:".count).trimmingCharacters(in: .whitespaces)
            }
            if line.contains("#/components/parameters/IdempotencyKey") {
                declared.insert(operation)
            }
        }
        #expect(declared.count == 39)
        #expect(IdempotencyKeyMiddleware.supportedOperationIDs == declared)
    }

    @Test("sandbox exec and unsupported CLI mutations remain headerless; explicit keys pass through")
    func unsupportedMutationsStayHeaderless() async throws {
        let header = HTTPField.Name("Idempotency-Key")!
        let captured = Mutex<[HTTPRequest]>([])
        let next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?) = {
            request, _, _ in
            captured.withLock { $0.append(request) }
            return (HTTPResponse(status: .created), nil)
        }
        let middleware = IdempotencyKeyMiddleware()
        for (method, path, operation) in [
            (HTTPRequest.Method.post, "/api/sandboxes/one/exec", "createSandboxExecSession"),
            (.post, "/api/sandboxes/one/exec", "createSandboxExecSession"),  // repeat after wake
            (.put, "/api/volumes/one", "updateVolume"),
            (.post, "/api/api-keys", "createAPIKey"),
            (.post, "/future", "futureMutation"),
        ] {
            _ = try await middleware.intercept(
                HTTPRequest(method: method, scheme: nil, authority: nil, path: path), body: nil, baseURL: baseURL,
                operationID: operation, next: next)
        }
        #expect(captured.withLock { $0 }.allSatisfy { $0.headerFields[header] == nil })
        var explicit = HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/api/api-keys")
        explicit.headerFields[header] = "caller-guarantee"
        _ = try await middleware.intercept(
            explicit, body: nil, baseURL: baseURL, operationID: "createAPIKey", next: next)
        #expect(captured.withLock { $0.last?.headerFields[header] } == "caller-guarantee")
    }

    @Test("supported mutation retains one key and body across the existing token-refresh replay")
    func supportedMutationRefreshKeepsKey() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st_old", refreshToken: "rt_old"), for: "test")
            let tokenTransport = MockTransport(responses: [.init(statusCode: 200, json: Self.tokenJSON)])
            let session = StratoClient.authenticatedSession(
                serverURL: baseURL, contextName: "test", credentialStore: store, transport: tokenTransport
            ).credentials
            let auth = AuthenticationMiddleware(session: session)
            let captured = Mutex<[(HTTPRequest, Data?)]>([])
            let terminal:
                @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?) = {
                    request, body, _ in
                    let bytes: Data?
                    if let body { bytes = try await Data(collecting: body, upTo: 1024) } else { bytes = nil }
                    let first = captured.withLock { state in
                        state.append((request, bytes))
                        return state.count == 1
                    }
                    return (HTTPResponse(status: first ? .unauthorized : .created), nil)
                }
            let signed: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?) =
                { request, body, url in
                    try await auth.intercept(request, body: body, baseURL: url, operationID: "createVM", next: terminal)
                }
            let body = Data(#"{"name":"retry"}"#.utf8)
            _ = try await IdempotencyKeyMiddleware().intercept(
                HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/api/vms"), body: HTTPBody(body),
                baseURL: baseURL, operationID: "createVM", next: signed)
            let requests = captured.withLock { $0 }
            #expect(requests.count == 2)
            let header = HTTPField.Name("Idempotency-Key")!
            let key = try #require(requests[0].0.headerFields[header])
            #expect(UUID(uuidString: key) != nil)
            #expect(requests[1].0.headerFields[header] == key)
            #expect(requests[0].1 == body)
            #expect(requests[1].1 == body)
            #expect(requests[0].0.headerFields[.authorization] == "Bearer st_old")
            #expect(requests[1].0.headerFields[.authorization] == "Bearer st_new")
        }
    }

    @Test("Sends bearer token, builds the operation's path, and decodes the response")
    func testAuthenticatedGet() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [.init(statusCode: 200, json: Self.operationJSON)])
            let client = try makeClient(transport: transport, directory: directory)

            let operation =
                try await client
                .getOperation(path: .init(operationID: Self.operationID)).ok.body.json
            #expect(operation.succeeded)
            #expect(operation.kind == .boot)

            let request = try #require(transport.recordedRequests.first)
            #expect(request.path == "/api/operations/\(Self.operationID)")
            #expect(request.authorization == "Bearer st_old")
        }
    }

    @Test("Says so when the server marks an endpoint as deprecated")
    func deprecatedEndpoint() async throws {
        let notices = Mutex(0)
        let middleware = DeprecationMiddleware { notices.withLock { $0 += 1 } }
        for value in [nil, "@1798502400"] {
            let (response, _) = try await middleware.intercept(
                HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/api/projects/one/members"), body: nil,
                baseURL: baseURL, operationID: "listProjectMembers"
            ) { _, _, _ in
                var response = HTTPResponse(status: .ok)
                response.headerFields[HTTPField.Name("Deprecation")!] = value
                return (response, nil)
            }
            #expect(response.status == .ok)
            #expect(notices.withLock { $0 } == (value == nil ? 0 : 1))
        }
    }

    @Test("Query parameters from the spec reach the wire")
    func testListQuery() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let page = #"{"items": [], "total": 0, "limit": 500, "offset": 0}"#
            let transport = MockTransport(responses: [.init(statusCode: 200, json: page)])
            let client = try makeClient(transport: transport, directory: directory)

            let result = try await client.listVMs(query: .init(limit: listPageLimit)).ok.body.json
            #expect(result.total == 0)

            let request = try #require(transport.recordedRequests.first)
            #expect(request.path == "/api/vms")
            #expect(request.query == "limit=500")
        }
    }

    @Test("On 401: refreshes once, persists the rotated pair, and retries")
    func testRefreshOn401() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 401, json: #"{"error": true, "reason": "Unauthorized"}"#),
                .init(statusCode: 200, json: Self.tokenJSON),
                .init(statusCode: 200, json: Self.operationJSON),
            ])
            let client = try makeClient(transport: transport, directory: directory)

            let operation =
                try await client
                .getOperation(path: .init(operationID: Self.operationID)).ok.body.json
            #expect(operation.succeeded)

            let requests = transport.recordedRequests
            #expect(requests.count == 3)
            #expect(requests[1].path == "/oauth/token")
            #expect(requests[1].bodyText == "grant_type=refresh_token&refresh_token=rt_old")
            #expect(requests[2].authorization == "Bearer st_new")

            // The rotated pair was persisted for the next invocation.
            let stored = try CredentialStore(directory: directory).credentials(for: "test")
            #expect(stored?.accessToken == "st_new")
            #expect(stored?.refreshToken == "rt_new")
        }
    }

    @Test("A rejected refresh clears credentials and asks for a fresh login")
    func testRefreshRejected() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 401, json: #"{"error": true, "reason": "Unauthorized"}"#),
                .init(statusCode: 400, json: #"{"error": "invalid_grant"}"#),
            ])
            let client = try makeClient(transport: transport, directory: directory)

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID))
            }
            let thrown = try #require(error)
            guard case .notLoggedIn = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected notLoggedIn")
                return
            }
            #expect(try CredentialStore(directory: directory).credentials(for: "test") == nil)
        }
    }

    @Test("An already-expired access token refreshes proactively before the request")
    func testProactiveRefresh() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 200, json: Self.tokenJSON),
                .init(statusCode: 200, json: Self.operationJSON),
            ])
            let client = try makeClient(
                transport: transport, directory: directory,
                expiresAt: Date().addingTimeInterval(-60))

            _ = try await client.getOperation(path: .init(operationID: Self.operationID)).ok.body.json

            let requests = transport.recordedRequests
            #expect(requests.first?.path == "/oauth/token")
            #expect(requests.last?.authorization == "Bearer st_new")
        }
    }

    @Test(
        "Server errors surface the {reason} body as a CLIError, with the missing permission",
        arguments: [
            (#"{"error": true, "reason": "Missing scope"}"#, "Missing scope"),
            (
                #"{"error": true, "reason": "This takes vm:restart, and no policy gives you that.", "refusal": {"permission": "vm:restart", "cause": "no_policy", "policies": []}}"#,
                "This takes vm:restart, and no policy gives you that."
            ),
            (
                #"{"error": true, "reason": "System administrator access required", "refusal": {"permission": "platform:readAuditEvents", "cause": "system_administrator", "policies": []}}"#,
                "System administrator access required (needs platform:readAuditEvents)"
            ),
        ])
    func testErrorBody(body: String, expected: String) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 403, json: body)
            ])
            let client = try makeClient(transport: transport, directory: directory)

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID))
            }
            let thrown = try #require(error)
            guard case .api(let status, let message) = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected an api error")
                return
            }
            #expect(status == 403)
            #expect(message == expected)
        }
    }

    @Test("Missing credentials fail fast with a login hint")
    func testNotLoggedIn() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let client = StratoClient.authenticatedSession(
                serverURL: baseURL, contextName: "nope",
                credentialStore: CredentialStore(directory: directory),
                transport: MockTransport(responses: [])
            ).client

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID))
            }
            let thrown = try #require(error)
            guard case .notLoggedIn = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected notLoggedIn")
                return
            }
        }
    }

    @Test("A response body the spec does not describe is reported as contract drift")
    func testResponseBodyDrift() async throws {
        try await withTemporaryDirectoryAsync { directory in
            // `status` is a closed enum in the spec; a value outside it means
            // the control plane is ahead of this binary.
            let drifted = Self.operationJSON.replacingOccurrences(of: "succeeded", with: "quantum")
            let transport = MockTransport(responses: [.init(statusCode: 200, json: drifted)])
            let client = try makeClient(transport: transport, directory: directory)

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID))
            }
            let thrown = try #require(error)
            guard case .unexpectedResponse = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected unexpectedResponse")
                return
            }
        }
    }

    /// The status path is separate from the body path above: an undocumented
    /// *success* status sails past `ErrorMappingMiddleware`, and the generated
    /// `.ok` accessor then throws in the caller's frame rather than inside the
    /// runtime's `ClientError`. It still has to reach the user as drift.
    @Test("A success status the spec does not describe is reported as contract drift")
    func testResponseStatusDrift() async throws {
        try await withTemporaryDirectoryAsync { directory in
            // `getOperation` documents 200 only.
            let transport = MockTransport(responses: [.init(statusCode: 201, json: Self.operationJSON)])
            let client = try makeClient(transport: transport, directory: directory)

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID)).ok
            }
            let thrown = try #require(error)
            guard case .unexpectedResponse = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected unexpectedResponse, got \(String(describing: CLIError.from(thrown)))")
                return
            }
        }
    }

    @Test("A canceled caller leaves the ongoing rotation available to the next caller", .timeLimit(.minutes(1)))
    func canceledRefreshWaiter() async throws {
        struct PausedRefresh: ClientTransport {
            let started: AsyncStream<Void>.Continuation
            let release: AsyncStream<Void>
            let replies: MockTransport

            func send(
                _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
            ) async throws -> (HTTPResponse, HTTPBody?) {
                started.finish()
                for await _ in release {}
                return try await replies.send(request, body: body, baseURL: baseURL, operationID: operationID)
            }
        }
        try await withTemporaryDirectoryAsync { directory in
            let start = AsyncStream<Void>.makeStream()
            let gate = AsyncStream<Void>.makeStream()
            let transport = PausedRefresh(
                started: start.continuation, release: gate.stream,
                replies: MockTransport(responses: [.init(statusCode: 200, json: Self.tokenJSON)]))
            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(
                    accessToken: "st_old", refreshToken: "rt_old", expiresAt: Date(timeIntervalSince1970: 1)),
                for: "test")
            let session = StratoClient.authenticatedSession(
                serverURL: baseURL, contextName: "test", credentialStore: store, transport: transport
            ).credentials
            let first = Task { try await session.authorization().accessToken }
            for await _ in start.stream {}
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            gate.continuation.finish()
            let token = try await session.authorization().accessToken
            #expect(token == "st_new")
            #expect(transport.replies.recordedRequests.count == 1)
            #expect(try store.credentials(for: "test")?.refreshToken == "rt_new")
        }
    }

    /// The refresh dedupe is the subtlest logic in the client: replaying an
    /// already-rotated refresh token revokes the session server-side, so a
    /// burst of parallel 401s must produce exactly one `/oauth/token` call.
    @Test("Concurrent 401s share one refresh instead of racing it")
    func testConcurrentRefreshIsDeduped() async throws {
        try await withTemporaryDirectoryAsync { directory in
            // Answered by content, not by arrival order: with requests in
            // flight together the order is undefined.
            let transport = MockTransport { request in
                if request.path == "/oauth/token" {
                    return .init(statusCode: 200, json: Self.tokenJSON)
                }
                guard request.authorization == "Bearer st_new" else {
                    return .init(statusCode: 401, json: #"{"error": true, "reason": "Unauthorized"}"#)
                }
                return .init(statusCode: 200, json: Self.operationJSON)
            }
            let client = try makeClient(transport: transport, directory: directory)

            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        _ =
                            try await client
                            .getOperation(path: .init(operationID: Self.operationID)).ok.body.json
                    }
                }
                try await group.waitForAll()
            }

            let refreshes = transport.recordedRequests.filter { $0.path == "/oauth/token" }
            #expect(refreshes.count == 1)
            // Every caller still got through, each on the rotated token.
            let reads = transport.recordedRequests.filter { $0.path != "/oauth/token" }
            #expect(reads.filter { $0.authorization == "Bearer st_new" }.count == 8)
        }
    }

    /// A rejected grant and an unreachable endpoint are different verdicts: only
    /// the former means the session is gone.
    @Test("A transient failure at the token endpoint leaves credentials intact")
    func testRefreshTransientFailure() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 401, json: #"{"error": true, "reason": "Unauthorized"}"#),
                .init(statusCode: 502, json: "<html>Bad Gateway</html>"),
            ])
            let client = try makeClient(transport: transport, directory: directory)

            let error = await #expect(throws: (any Error).self) {
                try await client.getOperation(path: .init(operationID: Self.operationID))
            }
            let thrown = try #require(error)
            guard case .api(let status, _) = try #require(CLIError.from(thrown)) else {
                Issue.record("Expected an api error, got \(String(describing: CLIError.from(thrown)))")
                return
            }
            #expect(status == 502)

            // The refresh token survives, so the next invocation can retry
            // instead of sending the user back through the browser.
            let stored = try CredentialStore(directory: directory).credentials(for: "test")
            #expect(stored?.refreshToken == "rt_old")
        }
    }

    /// The `guard`/rethrow in `runHandlingCLIErrors` is load-bearing for
    /// ArgumentParser's own control-flow errors and for ordinary failures like
    /// an unreadable `--ssh-key-file`, so `from` must not claim everything.
    @Test("An error that is not the API layer's keeps bubbling")
    func testUnrelatedErrorIsNotClaimed() {
        struct Unrelated: Error {}
        #expect(CLIError.from(Unrelated()) == nil)
        #expect(CLIError.from(CocoaError(.fileNoSuchFile)) == nil)
    }

    @Test("A 204 endpoint completes with no body")
    func testNoContentResponse() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [.empty()])
            let client = try makeClient(transport: transport, directory: directory)

            _ = try await client.deleteNetwork(path: .init(networkId: Self.operationID)).noContent

            let request = try #require(transport.recordedRequests.first)
            #expect(request.request.method == .delete)
            #expect(request.path == "/api/networks/\(Self.operationID)")
        }
    }
}
