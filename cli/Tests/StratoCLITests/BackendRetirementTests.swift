import Foundation
import StratoAPIClient
import Testing

@testable import StratoCLICore

@Suite("Cooperative TCP backend retirement")
struct BackendRetirementTests {
    private static let lb = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"
    private static let backend = "0b0ad5cd-3c5a-4a4b-9a43-0a3f7f2c1a11"

    private func transport(_ responses: [MockTransport.ScriptedResponse]) -> MockTransport {
        let id = Self.lb
        let json = """
            {"id":"\(id)","name":"api","projectId":"\(id)","logicalNetworkId":"\(id)","vip":"10.0.0.2",
             "protocol":"tcp","desiredState":"active","observedState":"active","generation":7,"observedGeneration":7,
             "healthCheck":{"enabled":true,"intervalSeconds":2,"timeoutSeconds":1,"successThreshold":1,
             "failureThreshold":2},"listeners":[],"backends":[]}
            """
        return MockTransport(responses: [.init(statusCode: 200, json: json)] + responses)
    }

    private func retire(
        _ transport: MockTransport, timeout: Double = 30,
        sleeper: @escaping @Sendable (Double) async throws -> Void = { _ in }
    ) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st_x", refreshToken: "rt_x"), for: "test")
            let client = StratoClient.authenticatedSession(
                serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
                credentialStore: store, transport: transport
            ).client
            try await retireBackend(
                loadBalancer: Self.lb, backend: Self.backend, graceSeconds: 15,
                timeout: timeout, client: client, sleeper: sleeper)
        }
    }

    @Test("A waiting response polls with the original generation until removal")
    func polls() async throws {
        let mock = transport([.empty(statusCode: 202), .empty()])
        try await retire(mock)
        let requests = mock.recordedRequests
        #expect(requests.map { $0.request.method.rawValue } == ["GET", "POST", "POST"])
        for request in requests.dropFirst() {
            #expect(request.path == "/api/load-balancers/\(Self.lb)/backends/\(Self.backend)/retire")
            #expect(request.query?.contains("generation=7") == true)
            #expect(request.query?.contains("graceSeconds=15") == true)
        }
    }

    @Test("No fallback to immediate deletion on an older server or changed membership", arguments: [404, 409])
    func refusesFallback(_ status: Int) async throws {
        let mock = transport([.init(statusCode: status, json: #"{"reason":"unavailable"}"#)])
        await #expect(throws: (any Error).self) { try await retire(mock) }
        #expect(mock.recordedRequests.map { $0.request.method.rawValue } == ["GET", "POST"])
    }

    @Test("Timeout during a wait never sends another attempt")
    func timeout() async throws {
        let mock = transport([.empty(statusCode: 202)])
        do {
            try await retire(mock, timeout: 0.5) { _ in try await Task.sleep(for: .seconds(2)) }
            Issue.record("Expected timeout")
        } catch CLIError.timedOut {
            #expect(mock.recordedRequests.count == 2)
        }
    }
}
