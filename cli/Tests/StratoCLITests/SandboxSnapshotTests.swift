import Foundation
import Testing

@testable import StratoCLICore

@Suite("Sandbox snapshot requests")
struct SandboxSnapshotTests {
    static let sandboxID = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"

    private func client(_ transport: MockTransport, in directory: URL) throws -> StratoClient.AuthenticatedSession {
        let store = CredentialStore(directory: directory)
        try store.store(StoredCredentials(accessToken: "st", refreshToken: "rt"), for: "test")
        return StratoClient.authenticatedSession(
            serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
            credentialStore: store, transport: transport)
    }

    @Test(
        "Flags become the fields the API expects, and nothing else is sent",
        arguments: [
            (nil, false, false, nil, "{}"),
            ("warm", true, false, 0, #"{"name":"warm","stop":true,"ttlSeconds":0}"#),
            (nil, false, true, 60, #"{"stop":true,"suspend":true,"ttlSeconds":60}"#),
        ] as [(String?, Bool, Bool, Int?, String)])
    func request(name: String?, stop: Bool, suspend: Bool, ttl: Int?, expected: String) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(
                    statusCode: 202,
                    json: """
                        {"resource":{"id":"00000000-0000-0000-0000-000000000009","name":"warm","status":"creating"},
                        "targetGeneration":1,"mutationId":"00000000-0000-0000-0000-000000000001"}
                        """)
            ])
            let (accepted, snapshot) = try await requestSandboxSnapshot(
                client(transport, in: directory).client, sandboxID: Self.sandboxID, name: name, stop: stop,
                suspend: suspend, ttlSeconds: ttl)
            #expect(accepted.id == "00000000-0000-0000-0000-000000000001")
            #expect(snapshot.id == "00000000-0000-0000-0000-000000000009")
            let request = try #require(transport.recordedRequests.first)
            #expect(request.path == "/api/sandboxes/\(Self.sandboxID)/snapshots")
            let sent = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? NSDictionary
            let wanted = try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary
            #expect(sent == wanted)
        }
    }

    @Test("A refusal reaches the user with the server's reason")
    func refusal() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 409, json: #"{"error":true,"reason":"Sandbox is not running"}"#)
            ])
            let error = await #expect(throws: (any Error).self) {
                try await requestSandboxSnapshot(
                    client(transport, in: directory).client, sandboxID: Self.sandboxID, name: nil, stop: false,
                    suspend: false, ttlSeconds: nil)
            }
            let mapped = try #require(error.flatMap(CLIError.from))
            #expect(mapped.description == "Sandbox is not running (HTTP 409)")
        }
    }
}
