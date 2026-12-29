import Foundation
import Testing

@testable import StratoCLICore

/// `strato sandbox stop` leaves the choice to the control plane by default,
/// which suspends when it can and pauses otherwise (STR-312). `--suspend` and
/// `--pause` pin the mode with an explicit `suspend` field.
@Suite("Sandbox stop")
struct SandboxStopTests {
    static let sandboxID = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"
    static let mutationID = "00000000-0000-0000-0000-000000000001"
    static let acceptedJSON = """
        {"resource":{"name":"sandbox-1","environment":"test","image":"alpine",
        "cpus":1,"memory":268435456,"env":{},"envValuesHidden":false,"status":"Running",
        "conditions":{"converged":false,"targetGeneration":3,"observedGeneration":2}},
        "targetGeneration":3,"mutationId":"\(mutationID)"}
        """

    private func stop(_ mode: SandboxStopMode) async throws -> (AcceptedMutation, MockTransport.RecordedRequest) {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st", refreshToken: "rt"), for: "test")
            let transport = MockTransport(responses: [.init(statusCode: 202, json: Self.acceptedJSON)])
            let client = StratoClient.authenticatedSession(
                serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
                credentialStore: store, transport: transport
            ).client
            let accepted = try await requestSandboxStop(client, sandboxID: Self.sandboxID, mode: mode)
            return (accepted, try #require(transport.recordedRequests.first))
        }
    }

    @Test("A plain stop sends no body, so the control plane picks suspend or pause")
    func plainStopSendsNoBody() async throws {
        let (accepted, request) = try await stop(.automatic)
        #expect(accepted.id == Self.mutationID)
        #expect(request.request.method == .post)
        #expect(request.path == "/api/sandboxes/\(Self.sandboxID)/stop")
        #expect(request.bodyText.isEmpty)
    }

    @Test(
        "--suspend and --pause send an explicit suspend field to the same endpoint",
        arguments: [
            (SandboxStopMode.suspend, true), (.pause, false),
        ])
    func explicitModesSendField(mode: SandboxStopMode, expected: Bool) async throws {
        let (accepted, request) = try await stop(mode)
        #expect(accepted.id == Self.mutationID)
        #expect(request.path == "/api/sandboxes/\(Self.sandboxID)/stop")
        let body = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? [String: Any]
        #expect(body?["suspend"] as? Bool == expected)
    }
}
