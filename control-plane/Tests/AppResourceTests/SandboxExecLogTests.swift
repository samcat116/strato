import Foundation
import NIOConcurrencyHelpers
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// Recorded command input and output (STR-320), from the agent's messages to
/// Loki and back through the logs endpoint, with a stand-in for Loki.
@Suite("Sandbox Exec Logs", .serialized, .postgresFixture)
struct SandboxExecLogTests {

    private struct Pushed: Decodable {
        struct Stream: Decodable {
            let stream: [String: String]
            let values: [[String]]
        }
        let streams: [Stream]
    }

    private struct Packed: Decodable {
        let _entry: String
        let session_id: String
    }

    private final class FakeLoki: Sendable {
        let lines = NIOLockedValueBox<[(stream: String, session: String, text: String)]>([])
        let queries = NIOLockedValueBox<[String]>([])
    }

    private func withLoki(_ test: (ExecReplicas, FakeLoki) async throws -> Void) async throws {
        let loki = FakeLoki()
        var environment = Environment.testing
        environment.arguments = ["vapor"]
        let origin = try await Application.make(environment)
        origin.on(.POST, "loki", "api", "v1", "push", body: .collect(maxSize: "4mb")) { req in
            for stream in try req.content.decode(Pushed.self).streams where stream.stream["source"] == "exec" {
                for value in stream.values {
                    let line = try JSONDecoder().decode(Packed.self, from: Data(value[1].utf8))
                    loki.lines.withLockedValue {
                        $0.append((stream.stream["stream"] ?? "", line.session_id, line._entry))
                    }
                }
            }
            return HTTPStatus.noContent
        }
        origin.get("loki", "api", "v1", "query_range") { req -> LokiQueryAnswer in
            loki.queries.withLockedValue { $0.append(req.query["query"] ?? "") }
            return LokiQueryAnswer()
        }
        do {
            try await origin.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(origin.http.server.shared.localAddress?.port)
            try await withExecReplicas { replicas in
                replicas.edge.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["LOKI_ENDPOINT": "http://127.0.0.1:\(port)"], for: .testing)
                try #require(replicas.edge.lokiEnabled)
                try await test(replicas, loki)
            }
        } catch {
            await origin.server.shutdown()
            try? await origin.asyncShutdown()
            throw error
        }
        await origin.server.shutdown()
        try await origin.asyncShutdown()
    }

    private struct LokiQueryAnswer: Content {
        struct Payload: Content {
            var resultType = "streams"
            var result: [String] = []
        }
        var status = "success"
        var data = Payload()
    }

    @Test("A command without a terminal is recorded, and one with a terminal is not", arguments: [false, true])
    func recordsByTerminal(tty: Bool) async throws {
        try await withLoki { replicas, loki in
            let fixture = replicas.fixture
            let session = try await fixture.mint(.sandbox, port: replicas.edgePort, tty: tty, on: replicas.edge)
                .content.decode(ExecMintResponse.self)
            let client = try await fixture.attach(session, port: replicas.edgePort, on: replicas.edge)
            _ = try await fixture.nextForAgent()
            try fixture.report(GuestExecStartedMessage(sessionId: session.sessionId))
            #expect(try await client.nextControlFrame().type == "ready")

            client.send(binary: Data("ls\n".utf8))
            _ = try await fixture.nextForAgent()
            for (stream, text) in [("stdout", "a\nb"), ("stderr", "warning\n")] {
                try fixture.report(
                    GuestExecOutputMessage(sessionId: session.sessionId, stream: stream, rawData: Data(text.utf8)))
                _ = try await client.nextFrame()
            }
            try fixture.report(GuestExecExitMessage(sessionId: session.sessionId, exitCode: 0))
            #expect(try await client.nextControlFrame().type == "exit")

            // A session's recording creates the queue to Loki when it attaches.
            #expect((replicas.edge.sandboxExecLogIngestorIfCreated == nil) == tty)
            guard !tty else { return }
            for _ in 0..<100 where loki.lines.withLockedValue({ $0.count }) < 4 {
                try await Task.sleep(for: .milliseconds(20))
            }
            let lines = loki.lines.withLockedValue { $0 }
            #expect(lines.count == 4)
            #expect(lines.allSatisfy { $0.session == session.sessionId })
            #expect(lines.filter { $0.stream == "stdin" }.map(\.text) == ["ls"])
            #expect(lines.filter { $0.stream == "stdout" }.map(\.text) == ["a", "b"])
            #expect(lines.filter { $0.stream == "stderr" }.map(\.text) == ["warning"])
        }
    }

    @Test("Reading recordings takes the exec permission, and plain logs leave them out")
    func readingNeedsExec() async throws {
        try await withLoki { replicas, loki in
            let fixture = replicas.fixture
            let db = replicas.edge.db
            let user = try #require(try await User.find(fixture.userID, on: db))
            let readOnly = try await user.generateAPIKey(
                on: db, name: "read only",
                restriction: CredentialRestriction(storedActions: ["sandbox:read"], nodeType: nil, nodeID: nil))
            let sessionID = UUID()
            func status(_ query: String, key: String) async throws -> HTTPStatus {
                try await replicas.edge.client.get(
                    URI(string: "http://127.0.0.1:\(replicas.edgePort)\(fixture.path(.sandbox))/logs?\(query)")
                ) { $0.headers.bearerAuthorization = .init(token: key) }.status
            }

            #expect(try await status("limit=5", key: readOnly) == .ok)
            #expect(try await status("source=exec", key: readOnly) == .forbidden)
            #expect(try await status("source=exec&sessionId=\(sessionID)", key: fixture.apiKey) == .ok)
            #expect(try await status("source=other", key: fixture.apiKey) == .badRequest)
            #expect(try await status("sessionId=\(sessionID)", key: fixture.apiKey) == .badRequest)
            #expect(try await status("start=1e300", key: fixture.apiKey) == .badRequest)
            #expect(try await status("end=nan", key: fixture.apiKey) == .badRequest)

            let sandbox = fixture.sandboxID.uuidString
            #expect(
                loki.queries.withLockedValue { $0 } == [
                    #"{sandbox_id="\#(sandbox)", source="workload"}"#,
                    #"{sandbox_id="\#(sandbox)", source="exec"} |= `\#(sessionID)` | unpack | session_id=`\#(sessionID)`"#,
                ])
        }
    }
}
