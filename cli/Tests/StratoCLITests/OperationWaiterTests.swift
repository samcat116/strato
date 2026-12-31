import Foundation
import StratoAPIClient
import Synchronization
import Testing

@testable import StratoCLICore

/// Counts the waiter's sleeps, which the `Sendable` sleeper closure cannot do
/// with a captured `var`.
private actor SleepCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

@Suite("OperationWaiter")
struct OperationWaiterTests {
    private static let operationID = "6f9619ff-8b86-4d01-b42d-00cf4fc964ff"

    private static func json(
        status: String, error: String? = nil,
        resourceKind: String = "virtual_machine", kind: String = "boot"
    ) -> String {
        let errorField = error.map { ", \"error\": \"\($0)\"" } ?? ""
        return """
            {"id": "\(operationID)", "resourceKind": "\(resourceKind)",
             "resourceId": "\(operationID)", "kind": "\(kind)", "status": "\(status)"\(errorField)}
            """
    }

    private func client(transport: MockTransport, directory: URL) throws -> any APIProtocol {
        let store = CredentialStore(directory: directory)
        try store.store(StoredCredentials(accessToken: "st_x", refreshToken: "rt_x"), for: "test")
        return StratoClient.authenticatedSession(
            serverURL: URL(string: "https://strato.example.com")!, contextName: "test",
            credentialStore: store, transport: transport
        ).client
    }

    @Test("Polls until the operation succeeds")
    func testWaitsForSuccess() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 200, json: Self.json(status: "pending", resourceKind: "volume", kind: "create")),
                .init(statusCode: 200, json: Self.json(status: "succeeded", resourceKind: "volume", kind: "create")),
            ])
            let waiter = OperationWaiter(pollInterval: 0, timeout: 60, sleeper: { _ in })

            let final = try await waiter.wait(
                for: AcceptedMutation(id: Self.operationID),
                client: try client(transport: transport, directory: directory))
            #expect(final.succeeded)
            #expect(final.resourceKind == .volume)
            #expect(final.kind == .create)
            #expect(transport.recordedRequests.count == 2)
            #expect(transport.recordedRequests.first?.path == "/api/operations/\(Self.operationID)")
        }
    }

    @Test("Too many requests make the waiter pause, not give up")
    func rateLimited() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let refusal = MockTransport.ScriptedResponse(
                statusCode: 429, json: #"{"error":true,"reason":"Rate limit exceeded."}"#)
            let transport = MockTransport(responses: [
                refusal, .init(statusCode: 200, json: Self.json(status: "pending")), refusal,
                .init(statusCode: 200, json: Self.json(status: "succeeded")),
            ])
            let pauses = Mutex<[Double]>([])
            let waiter = OperationWaiter(
                pollInterval: 1, timeout: 60, sleeper: { seconds in pauses.withLock { $0.append(seconds) } })

            let final = try await waiter.wait(
                for: AcceptedMutation(id: Self.operationID),
                client: try client(transport: transport, directory: directory))
            #expect(final.succeeded)
            #expect(pauses.withLock { $0 } == [10, 1, 10])
        }
    }

    @Test("No pause outlasts the timeout", arguments: [true, false])
    func pausesEndAtTheTimeout(refused: Bool) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let pending = Self.json(status: "pending")
            let transport = MockTransport { _ in
                refused
                    ? .init(statusCode: 429, json: #"{"error":true,"reason":"Rate limit exceeded."}"#)
                    : .init(statusCode: 200, json: pending)
            }
            // Time enough for the first request on a machine that stalls.
            let timeout = 5.0
            let longest = Mutex(0.0)
            let waiter = OperationWaiter(
                pollInterval: 30, timeout: timeout,
                sleeper: { seconds in
                    longest.withLock { $0 = max($0, seconds) }
                    try await Task.sleep(for: .seconds(min(seconds, 2 * timeout)))
                })

            await #expect(throws: CLIError.self) {
                try await waiter.wait(
                    for: AcceptedMutation(id: Self.operationID),
                    client: try client(transport: transport, directory: directory))
            }
            #expect(longest.withLock { $0 } <= timeout)
            #expect(transport.recordedRequests.count == 1)
        }
    }

    @Test("Invalid timeouts fail before polling", arguments: [Double.nan, .infinity, -.infinity, 1e300, -1, 0])
    func invalidTimeout(_ timeout: Double) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [])
            do {
                try await OperationWaiter(timeout: timeout).wait(
                    for: AcceptedMutation(id: Self.operationID),
                    client: try client(transport: transport, directory: directory))
                Issue.record("Expected invalid timeout")
            } catch CLIError.config(let message) {
                #expect(message.contains("--timeout"))
            }
            #expect(transport.recordedRequests.isEmpty)
        }
    }

    @Test("An in-flight read is cancelled at the deadline")
    func cancelInFlight() async throws {
        let deadline = try PollingDeadline(timeout: 0.1, message: "expired")
        let cancelled = Mutex(false)
        do {
            try await deadline.run {
                defer { cancelled.withLock { $0 = Task.isCancelled } }
                try await Task.sleep(for: .seconds(5))
            }
            Issue.record("Expected deadline to expire")
        } catch CLIError.timedOut(let message) {
            #expect(message == "expired")
        }
        #expect(cancelled.withLock { $0 })
    }

    @Test("A failed operation throws with its error message")
    func testFailure() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 200, json: Self.json(status: "failed", error: "no capacity"))
            ])
            let waiter = OperationWaiter(pollInterval: 0, timeout: 60, sleeper: { _ in })

            do {
                try await waiter.wait(
                    for: AcceptedMutation(id: Self.operationID),
                    client: try client(transport: transport, directory: directory))
                Issue.record("Expected operationFailed")
            } catch let error as CLIError {
                guard case .operationFailed(let kind, let message) = error else {
                    Issue.record("Unexpected error \(error)")
                    return
                }
                #expect(kind == "boot")
                #expect(message == "no capacity")
            }
        }
    }

    @Test("A lifecycle mutation id is polled from the first pass, with no sleep")
    func testWaitsOnAMutationIdWithNoSeed() async throws {
        // A generation-backed lifecycle mutation answers with the resource and
        // a `mutationId`, not an operation (STR-147), so the waiter must read
        // the operations endpoint straight away rather than sleeping a poll
        // interval first.
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 200, json: Self.json(status: "succeeded"))
            ])
            let slept = SleepCounter()
            let waiter = OperationWaiter(
                pollInterval: 5, timeout: 60, sleeper: { _ in await slept.record() })

            let final = try await waiter.wait(
                for: AcceptedMutation(id: Self.operationID),
                client: try client(transport: transport, directory: directory))
            #expect(final.succeeded)
            #expect(await slept.count == 0)
            #expect(transport.recordedRequests.count == 1)
            #expect(transport.recordedRequests.first?.path == "/api/operations/\(Self.operationID)")
        }
    }

    @Test("Interrupting a wait stops polling without changing the accepted mutation")
    func testInterruptedWait() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [
                .init(statusCode: 200, json: Self.json(status: "pending")),
                .init(statusCode: 200, json: Self.json(status: "succeeded")),
            ])
            let accepted = AcceptedMutation(id: Self.operationID)
            let api = try client(transport: transport, directory: directory)
            let interrupted = OperationWaiter(
                pollInterval: 0, timeout: 60, sleeper: { _ in throw CancellationError() })

            await #expect(throws: CancellationError.self) {
                try await interrupted.wait(for: accepted, client: api)
            }
            #expect(transport.recordedRequests.count == 1)

            let resumed = OperationWaiter(pollInterval: 0, timeout: 60, sleeper: { _ in })
            let final = try await resumed.wait(for: accepted, client: api)
            #expect(final.succeeded)
            #expect(transport.recordedRequests.count == 2)
            #expect(
                transport.recordedRequests.allSatisfy {
                    $0.request.method == .get && $0.path == "/api/operations/\(Self.operationID)"
                })
        }
    }

    @Test("A lost poll can be resumed using the same mutation id without resubmission")
    func testLostPollResumesObservation() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let disconnected = MockTransport(responses: [])
            let accepted = AcceptedMutation(id: Self.operationID)
            let waiter = OperationWaiter(pollInterval: 0, timeout: 60, sleeper: { _ in })
            await #expect(throws: (any Error).self) {
                try await waiter.wait(
                    for: accepted, client: try client(transport: disconnected, directory: directory))
            }
            #expect(disconnected.recordedRequests.count == 1)

            let reconnected = MockTransport(responses: [
                .init(statusCode: 200, json: Self.json(status: "succeeded"))
            ])
            let final = try await waiter.wait(
                for: accepted, client: try client(transport: reconnected, directory: directory))
            #expect(final.succeeded)
            #expect(reconnected.recordedRequests.count == 1)
            for request in disconnected.recordedRequests + reconnected.recordedRequests {
                #expect(request.request.method == .get)
                #expect(request.path == "/api/operations/\(Self.operationID)")
            }
        }
    }

    @Test("Gives up at the timeout")
    func testTimeout() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let transport = MockTransport(responses: [])
            let waiter = OperationWaiter(pollInterval: 0, timeout: 0, sleeper: { _ in })
            await #expect(throws: CLIError.self) {
                try await waiter.wait(
                    for: AcceptedMutation(id: Self.operationID),
                    client: try client(transport: transport, directory: directory))
            }
        }
    }
}
