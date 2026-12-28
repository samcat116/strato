import Foundation
import StratoAPIClient
import Synchronization
import Testing

@testable import StratoCLICore

@Suite("MigrationWaiter")
struct MigrationWaiterTests {
    private static let vmID = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"
    private static let migrationID = "0b0ad5cd-3c5a-4a4b-9a43-0a3f7f2c1a11"

    private static func json(_ status: String, extra: String = "") -> String {
        """
        {"id": "\(migrationID)", "vmId": "\(vmID)", "sourceAgentId": "\(vmID)", "targetAgentId": "\(vmID)",
         "status": "\(status)"\(extra)}
        """
    }

    private func wait(
        _ responses: [String], rateLimitFirst: Bool = false,
        sleeper: @escaping @Sendable (Double) async throws -> Void = { _ in }
    ) async throws -> (VMMigration, MockTransport) {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st_x", refreshToken: "rt_x"), for: "test")
            var script = responses.map { MockTransport.ScriptedResponse(statusCode: 200, json: $0) }
            if rateLimitFirst { script.insert(.init(statusCode: 429, json: #"{"reason":"retry"}"#), at: 0) }
            let transport = MockTransport(responses: script)
            let client = StratoClient.authenticatedSession(
                serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
                credentialStore: store, transport: transport
            ).client
            let accepted = VMMigration(
                id: Self.migrationID, vmId: Self.vmID, sourceAgentId: Self.vmID, targetAgentId: Self.vmID,
                status: .running)
            let final = try await MigrationWaiter(pollInterval: 0, timeout: 60, sleeper: sleeper)
                .wait(for: accepted, client: client)
            return (final, transport)
        }
    }

    @Test("Rate limiting backs off then observes the same move")
    func rateLimited() async throws {
        let pauses = Mutex<[Double]>([])
        let (final, transport) = try await wait([Self.json("succeeded")], rateLimitFirst: true) { seconds in
            pauses.withLock { $0.append(seconds) }
        }
        #expect(final.status == .succeeded)
        #expect(pauses.withLock { $0 } == [0, 10])
        #expect(transport.recordedRequests.count == 2)
        #expect(
            transport.recordedRequests.allSatisfy { $0.request.method == .get && $0.path.hasSuffix(Self.migrationID) })
    }

    @Test("Waits until the old host has let go of the VM too")
    func waitsForSuccess() async throws {
        let (final, transport) = try await wait([
            Self.json("running"), Self.json("completing"), Self.json("succeeded", extra: ", \"downtimeMs\": 40"),
        ])
        #expect(final.status == .succeeded)
        #expect(final.downtimeMs == 40)
        #expect(transport.recordedRequests.count == 3)
        #expect(
            transport.recordedRequests.first?.path == "/api/vms/\(Self.vmID)/migrations/\(Self.migrationID)")
    }

    @Test("A move that failed or was cancelled is an error, with the reason if there is one")
    func unsuccessfulEnds() async throws {
        for (body, expected) in [
            (Self.json("failed", extra: ", \"error\": \"the link broke\""), "the link broke"),
            (Self.json("cancelled"), "The move was cancelled."),
        ] {
            do {
                _ = try await wait([body])
                Issue.record("Expected operationFailed")
            } catch CLIError.operationFailed(_, let message) {
                #expect(message == expected)
            }
        }
    }
}
