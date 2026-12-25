import Foundation
import Testing

@testable import StratoCLICore

@Suite("Sandbox forks")
struct SandboxForkTests {
    private static let forks = ["a", "b"].map { SandboxFork(id: "id-\($0)", name: $0, operationId: "op-\($0)") }

    private func withClient(
        _ transport: MockTransport, _ test: (StratoClient.AuthenticatedSession) async throws -> Void
    ) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st", refreshToken: "rt"), for: "test")
            try await test(
                StratoClient.authenticatedSession(
                    serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
                    credentialStore: store, transport: transport))
        }
    }

    private static func operation(_ status: String, error: String? = nil) -> MockTransport.ScriptedResponse {
        .init(
            statusCode: 200,
            json: """
                {"resourceKind":"sandbox","resourceId":"00000000-0000-0000-0000-000000000009","kind":"create",
                "status":"\(status)"\(error.map { ",\"error\":\"\($0)\"" } ?? "")}
                """)
    }

    @Test("The request names the snapshot and carries only what was given")
    func request() async throws {
        let transport = MockTransport(responses: [.init(statusCode: 202, json: #"{"forks":[]}"#)])
        try await withClient(transport) { session in
            let forks = try await forkSandboxSnapshot(
                session.client, sandboxID: "s1", snapshotID: "c1",
                request: .init(count: 2, env: .init(additionalProperties: ["TASK": "7"])))
            #expect(forks.isEmpty)
        }
        let request = try #require(transport.recordedRequests.first)
        #expect(request.path == "/api/sandboxes/s1/snapshots/c1/fork")
        let sent = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? NSDictionary
        #expect(sent == ["count": 2, "env": ["TASK": "7"]] as NSDictionary)
    }

    @Test("Every entry of the JSON output has an error field, null without an error")
    func output() throws {
        for fork in Self.forks {
            let entry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fork)) as? [String: Any]
            #expect(entry?.keys.sorted() == ["error", "id", "name", "operationId", "status"])
            #expect(entry?["error"] is NSNull)
            #expect(try JSONDecoder().decode(SandboxFork.self, from: JSONEncoder().encode(fork)) == fork)
        }
    }

    @Test("Every fork is followed to its end, in the order of the request")
    func waiting() async throws {
        let transport = MockTransport { request in
            request.path.hasSuffix("op-a")
                ? Self.operation("failed", error: "no host has room") : Self.operation("succeeded")
        }
        try await withClient(transport) { session in
            let finished = try await waitForForks(Self.forks, client: session.client)
            #expect(finished.map(\.id) == ["id-a", "id-b"])
            #expect(finished.map(\.status) == [.failed, .succeeded])
            #expect(finished.map(\.error) == ["no host has room", nil])
        }
    }

    @Test("A fork that can't be followed is reported as pending, with the reason")
    func lostTrack() async throws {
        let transport = MockTransport { request in
            request.path.hasSuffix("op-a")
                ? .init(statusCode: 502, json: #"{"error":true,"reason":"bad gateway"}"#) : Self.operation("succeeded")
        }
        try await withClient(transport) { session in
            let finished = try await waitForForks(Self.forks, client: session.client)
            #expect(finished.map(\.status) == [.pending, .succeeded])
            #expect(finished[0].error == "bad gateway (HTTP 502)")
        }
    }
}
