import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// `POST /api/sandboxes/:id/exec/run` (STR-315): one request runs a command and
/// returns what it printed. The request goes to a replica that doesn't hold the
/// agent's socket, so every case also crosses the relay.
@Suite("Sandbox Exec Run", .serialized, .postgresFixture)
struct GuestExecRunTests {

    private struct RunBody: Content {
        var command = ["/bin/sh", "-c", "true"]
        var env: [String: String]?
        var timeoutSeconds: Int?
        var maxOutputBytes: Int?
    }

    private struct Failure: Content { let reason: String }

    private func run(
        _ body: RunBody = RunBody(), key: String? = nil, in replicas: ExecReplicas
    ) async throws -> ClientResponse {
        let fixture = replicas.fixture
        let url = URI(string: "http://127.0.0.1:\(replicas.edgePort)\(fixture.path(.sandbox))/exec/run")
        return try await replicas.edge.client.post(url) { req in
            req.headers.bearerAuthorization = .init(token: key ?? fixture.apiKey)
            try req.content.encode(body)
        }
    }

    /// Accept the command as the agent would, and check that its stdin closes.
    private func start(in replicas: ExecReplicas) async throws -> String {
        let start = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
        #expect(!start.tty)
        try replicas.fixture.report(GuestExecStartedMessage(sessionId: start.sessionID))
        let input = try await replicas.fixture.nextForAgent().decode(as: GuestExecInputMessage.self)
        #expect(input.eof)
        return start.sessionID
    }

    private func print(_ text: String, to stream: String, _ sessionID: String, in replicas: ExecReplicas) throws {
        try replicas.fixture.report(
            GuestExecOutputMessage(sessionId: sessionID, stream: stream, rawData: Data(text.utf8)))
    }

    private func activityLeases(on db: any Database) async throws -> Int {
        struct Row: Decodable { let count: Int }
        let sql = try #require(db as? any SQLDatabase)
        return try await sql.raw("SELECT COUNT(*)::int AS count FROM sandbox_activity_leases")
            .first(decoding: Row.self)?.count ?? 0
    }

    @Test("Output and exit code come back in one response")
    func returnsResult() async throws {
        try await withExecReplicas { replicas in
            async let response = run(in: replicas)
            let sessionID = try await start(in: replicas)
            try print("out", to: "stdout", sessionID, in: replicas)
            try print("err", to: "stderr", sessionID, in: replicas)
            try print("put", to: "stdout", sessionID, in: replicas)
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 3))

            #expect(try await response.status == .ok)
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.sessionId == sessionID)
            #expect(result.stdout == "output")
            #expect(result.stderr == "err")
            #expect(result.exitCode == 3)
            #expect(!result.truncated)
            #expect(!result.timedOut)
            #expect(try await activityLeases(on: replicas.edge.db) == 0)
        }
    }

    @Test("A command in a fork gets the fork's variables, and the request's own win")
    func forkVariables() async throws {
        try await withExecReplicas { replicas in
            let db = replicas.edge.db
            let fork = try #require(try await Sandbox.find(replicas.fixture.sandboxID, on: db))
            fork.restoredFromSnapshotId = UUID()
            fork.env = ["TASK": "fork", "MODEL": "m"]
            try await fork.save(on: db)

            async let response = run(RunBody(env: ["TASK": "request"]), in: replicas)
            let start = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
            #expect(start.optionalEnv?.values == ["TASK": "request", "MODEL": "m"])
            try replicas.fixture.report(GuestExecExitMessage(sessionId: start.sessionID, exitCode: 0))
            #expect(try await response.status == .ok)
        }
    }

    @Test("Output past the cap is dropped and flagged, and the exit code still arrives")
    func truncatesOutput() async throws {
        try await withExecReplicas { replicas in
            async let response = run(RunBody(maxOutputBytes: 5), in: replicas)
            let sessionID = try await start(in: replicas)
            for text in ["abc", "defg", "hij"] { try print(text, to: "stdout", sessionID, in: replicas) }
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 0))

            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.stdout == "abcde")
            #expect(result.truncated)
            #expect(result.exitCode == 0)
        }
    }

    @Test("Many small outputs of both streams come back whole when the other replica is slow to take them")
    func joinsSmallOutput() async throws {
        try await withExecReplicas { replicas in
            replicas.holder.interactiveSessionAdmission = InteractiveSessionAdmission(
                limits: InteractiveOutputLimits(
                    sessionBytes: 1024 * 1024, sessionFrames: 4, replicaBytes: 1024 * 1024, replicaSessions: 8),
                logger: replicas.holder.logger)
            async let response = run(in: replicas)
            let sessionID = try await start(in: replicas)
            // Handed over without a pause, so nearly all of it has to wait.
            let agentKey = replicas.fixture.agentKey
            var expected = (stdout: "", stderr: "")
            for index in 0..<2_000 {
                let stream = index.isMultiple(of: 2) ? "stdout" : "stderr"
                let output = GuestExecOutputMessage(
                    sessionId: sessionID, stream: stream, rawData: Data("\(index) ".utf8))
                try await replicas.holder.guestExecSessionManager.handleAgentMessage(
                    MessageEnvelope(message: output), fromAgentKey: agentKey)
                if stream == "stdout" { expected.stdout += "\(index) " } else { expected.stderr += "\(index) " }
            }
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 0))

            #expect(try await response.status == .ok)
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.stdout == expected.stdout)
            #expect(result.stderr == expected.stderr)
            #expect(result.exitCode == 0)
        }
    }

    @Test("A replica that stops answering doesn't hold up the answer after a timeout")
    func timesOutWithoutTheOtherReplica() async throws {
        try await withExecReplicas { replicas in
            let clock = ContinuousClock()
            let began = clock.now
            async let response = run(RunBody(timeoutSeconds: 2), in: replicas)
            let sessionID = try await start(in: replicas)
            try print("partial", to: "stdout", sessionID, in: replicas)
            // From here on nothing sent to the holder is acknowledged.
            await replicas.holder.replicaBridge.setPeerHandler(topic: AgentSessionRelay.topic) { _, _ in
                try await Task.sleep(for: .seconds(60))
                return nil
            }
            #expect(try await response.status == .ok)
            // Two seconds for the command and five of grace. Delivery alone
            // would wait ten for each acknowledgement.
            #expect(began.duration(to: clock.now) < .seconds(12))
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.timedOut)
            // The holder knows the time limit and stops the command by itself,
            // long before its lease on the session runs out.
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            #expect(began.duration(to: clock.now) < .seconds(12))
        }
    }

    @Test("A command that runs too long is stopped, and its output so far is returned")
    func timesOut() async throws {
        try await withExecReplicas { replicas in
            async let response = run(RunBody(timeoutSeconds: 2), in: replicas)
            let sessionID = try await start(in: replicas)
            try print("partial", to: "stdout", sessionID, in: replicas)
            let close = try await replicas.fixture.nextForAgent().decode(as: GuestExecCloseMessage.self)
            #expect(close.sessionID == sessionID)
            // The sandbox stays busy until the agent says the process is gone.
            #expect(try await activityLeases(on: replicas.edge.db) == 1)
            try replicas.fixture.report(GuestExecClosedMessage(sessionId: sessionID, reason: "closed"))

            #expect(try await response.status == .ok)
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.stdout == "partial")
            #expect(result.timedOut)
            #expect(result.exitCode == nil)
            #expect(try await activityLeases(on: replicas.edge.db) == 0)
        }
    }

    private enum SlowStart: CaseIterable { case confirmedLate, passedOnLate }

    @Test("The time limit doesn't wait for another replica to confirm the start", arguments: SlowStart.allCases)
    private func timesOutDuringDelivery(_ slow: SlowStart) async throws {
        try await withExecReplicas { replicas in
            let bridge = replicas.holder.replicaBridge
            let handler = try #require(await bridge.peerHandlers[AgentSessionRelay.topic])
            await bridge.setPeerHandler(topic: AgentSessionRelay.topic) { body, replica in
                let isStart = body.hasPrefix(#"{"open""#)
                if isStart, slow == .passedOnLate { try await Task.sleep(for: .seconds(3)) }
                let reply = try await handler(body, replica)
                if isStart, slow == .confirmedLate { try await Task.sleep(for: .seconds(6)) }
                return reply
            }
            let clock = ContinuousClock()
            let began = clock.now
            async let response = run(RunBody(timeoutSeconds: 1), in: replicas)
            let sessionID: String
            switch slow {
            case .confirmedLate:
                sessionID = try await start(in: replicas)
            case .passedOnLate:
                // The stop comes first and is refused, so the holder sends one.
                sessionID = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self).sessionID
            }
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            #expect(began.duration(to: clock.now) < (slow == .confirmedLate ? .seconds(4) : .seconds(8)))
            try replicas.fixture.report(GuestExecClosedMessage(sessionId: sessionID, reason: "closed"))
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.timedOut)
            #expect(began.duration(to: clock.now) < (slow == .confirmedLate ? .seconds(5) : .seconds(9)))
            #expect(try await activityLeases(on: replicas.edge.db) == 0)
        }
    }

    @Test("A timeout during a slow start is only reported once the agent answers", arguments: [true, false])
    func timesOutBeforeStart(agentAnswers: Bool) async throws {
        try await withExecReplicas { replicas in
            async let response = run(RunBody(timeoutSeconds: 1), in: replicas)
            let start = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            if agentAnswers {
                try replicas.fixture.report(GuestExecClosedMessage(sessionId: start.sessionID, reason: "closed"))
                let result = try await response.content.decode(GuestExecRunResponse.self)
                #expect(result.timedOut)
            } else {
                #expect(try await response.status == .badGateway)
                let reason = try await response.content.decode(Failure.self).reason
                #expect(reason.contains("may have run"))
            }
        }
    }

    @Test("A command that ends while its stop is on the way has an exit code")
    func endsBeforeTheStop() async throws {
        try await withExecReplicas { replicas in
            async let response = run(RunBody(timeoutSeconds: 1), in: replicas)
            let sessionID = try await start(in: replicas)
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 0))
            let result = try await response.content.decode(GuestExecRunResponse.self)
            #expect(result.exitCode == 0)
            #expect(!result.timedOut)
        }
    }

    private enum StartFailure: CaseIterable { case refused, unconfirmed }

    @Test(
        "The audit event of a failed start says refused only if the agent never got it",
        arguments: StartFailure.allCases, [true, false])
    private func auditsFailedStart(_ failure: StartFailure, isRun: Bool) async throws {
        try await withExecReplicas { replicas in
            await replicas.holder.replicaBridge.setPeerHandler(topic: AgentSessionRelay.topic) { _, _ in
                if failure == .refused { throw AgentSessionRelay.RelayError.agentNotConnected }
                try await Task.sleep(for: .seconds(60))
                return nil
            }
            if isRun {
                let response = try await run(in: replicas)
                #expect(response.status == .badGateway)
                let reason = try response.content.decode(Failure.self).reason
                #expect(reason.contains(failure == .refused ? "did not start" : "may have run"))
            } else {
                let fixture = replicas.fixture
                let session = try await fixture.mint(.sandbox, port: replicas.edgePort, on: replicas.edge)
                    .content.decode(ExecMintResponse.self)
                let client = try await fixture.attach(session, port: replicas.edgePort, on: replicas.edge)
                #expect(try await client.nextControlFrame().type == "error")
                try await client.waitForClose()
            }
            await replicas.edge.audit.flush()
            let ended = try #require(
                try await AuditEvent.query(on: replicas.edge.db)
                    .filter(\.$eventType == "sandbox.exec.ended").first())
            #expect(ended.metadata?["outcome"] == (failure == .refused ? "refused" : "disconnected"))
        }
    }

    @Test("A command that never reached its agent did not start, even if the agent was lost first")
    func losesAgentBeforeStartFails() async throws {
        try await withExecReplicas { replicas in
            let (arrivals, arrival) = AsyncStream.makeStream(of: Void.self)
            await replicas.holder.replicaBridge.setPeerHandler(topic: AgentSessionRelay.topic) { _, _ in
                arrival.yield()
                try await Task.sleep(for: .seconds(1))
                throw AgentSessionRelay.RelayError.agentNotConnected
            }
            async let response = run(in: replicas)
            for await _ in arrivals { break }
            await replicas.edge.guestExecSessionManager.closeAllSessions(
                forAgent: replicas.fixture.agentKey, reason: "agent lost", includingRelayed: true)
            #expect(try await response.status == .badGateway)
            let reason = try await response.content.decode(Failure.self).reason
            #expect(reason.contains("did not start"))
            #expect(try await activityLeases(on: replicas.edge.db) == 0)
        }
    }

    private enum Loss: CaseIterable { case refused, lostBeforeStart, lostAfterStart }

    @Test("A failure says whether the command may have run", arguments: Loss.allCases)
    private func reportsFailure(_ loss: Loss) async throws {
        try await withExecReplicas { replicas in
            async let response = run(in: replicas)
            switch loss {
            case .refused:
                let start = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
                try replicas.fixture.report(
                    GuestExecClosedMessage(sessionId: start.sessionID, reason: "no such file"))
            case .lostBeforeStart:
                #expect(try await replicas.fixture.nextForAgent().type == .guestExecStart)
                try await replicas.fixture.agent.close()
            case .lostAfterStart:
                _ = try await start(in: replicas)
                try await replicas.fixture.agent.close()
            }
            #expect(try await response.status == .badGateway)
            let reason = try await response.content.decode(Failure.self).reason
            let expected = loss == .refused ? "did not start: no such file" : "may have run"
            #expect(reason.contains(expected))
        }
    }

    @Test("A command whose input can't be closed is not left to time out", arguments: [true, false])
    func undeliveredEndOfInput(commandHadEnded: Bool) async throws {
        try await withExecReplicas { replicas in
            async let response = run(in: replicas)
            let start = try await replicas.fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
            // The replica with the agent forgets the session, so the input that
            // follows the start is refused.
            await replicas.holder.agentSessionRelay.maintain(now: .now + AgentSessionRelay.leaseDuration)
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            let manager = replicas.edge.guestExecSessionManager
            let agentKey = replicas.fixture.agentKey
            try await manager.handleAgentMessage(
                MessageEnvelope(message: GuestExecStartedMessage(sessionId: start.sessionID)), fromAgentKey: agentKey)
            if commandHadEnded {
                try await manager.handleAgentMessage(
                    MessageEnvelope(message: GuestExecExitMessage(sessionId: start.sessionID, exitCode: 3)),
                    fromAgentKey: agentKey)
                #expect(try await response.status == .ok)
                let result = try await response.content.decode(GuestExecRunResponse.self)
                #expect(result.exitCode == 3)
                #expect(!result.timedOut)
            } else {
                #expect(try await response.status == .badGateway)
                let reason = try await response.content.decode(Failure.self).reason
                #expect(reason.contains("may have run"))
                #expect(reason.contains("input"))
                await replicas.edge.audit.flush()
                let ended = try #require(
                    try await AuditEvent.query(on: replicas.edge.db)
                        .filter(\.$eventType == "sandbox.exec.ended").first())
                #expect(ended.metadata?["outcome"] == "terminated")
            }
        }
    }

    @Test("Cancelling the caller doesn't stop the command")
    func survivesCancellation() async throws {
        try await withExecReplicas { replicas in
            let minted = try await replicas.fixture.mint(.sandbox, port: replicas.edgePort, on: replicas.edge)
                .content.decode(ExecMintResponse.self)
            let stored = try #require(try await replicas.edge.coordination.pendingSession(minted.sessionId))
            let pending = try JSONDecoder().decode(
                GuestExecSessionManager.PendingExecSession.self, from: Data(stored.utf8))
            let manager = replicas.edge.guestExecSessionManager
            let caller = Task { try await manager.run(pending, timeout: .seconds(30), outputLimit: 100) }
            let sessionID = try await start(in: replicas)
            caller.cancel()
            try print("done", to: "stdout", sessionID, in: replicas)
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 0))
            let result = try await caller.value
            #expect(result.exitCode == 0)
            #expect(result.output.stdout == Data("done".utf8))
        }
    }

    @Test("A replica without a free session slot leaves the sandbox idle")
    func refusesAtCapacity() async throws {
        try await withExecReplicas { replicas in
            replicas.edge.interactiveSessionAdmission = InteractiveSessionAdmission(
                limits: InteractiveOutputLimits(
                    sessionBytes: 1024, sessionFrames: 8, replicaBytes: 4096, replicaSessions: 0),
                logger: replicas.edge.logger)
            let refused = try await run(in: replicas)
            #expect(refused.status == .serviceUnavailable)
            #expect(try await activityLeases(on: replicas.edge.db) == 0)
            await replicas.edge.audit.flush()
            let events = try await AuditEvent.query(on: replicas.edge.db)
                .filter(\.$eventType ~~ "sandbox.exec.").all()
            let requested = try #require(events.first { $0.eventType == "sandbox.exec.requested" })
            #expect(requested.status == nil)
            let ended = try #require(events.first { $0.eventType == "sandbox.exec.ended" })
            #expect(ended.metadata?["outcome"] == "refused")
        }
    }

    @Test("It takes the same permission as an exec session, and rejects limits out of range")
    func refusesBadRequests() async throws {
        try await withExecReplicas { replicas in
            let db = replicas.edge.db
            let user = try #require(try await User.find(replicas.fixture.userID, on: db))
            let readOnly = try await user.generateAPIKey(
                on: db, name: "read only",
                restriction: CredentialRestriction(storedActions: ["sandbox:read"], nodeType: nil, nodeID: nil))
            #expect(try await run(key: readOnly, in: replicas).status == .forbidden)
            let execOnly = try await user.generateAPIKey(
                on: db, name: "exec only",
                restriction: CredentialRestriction(storedActions: ["sandbox:exec"], nodeType: nil, nodeID: nil))
            for body in [RunBody(timeoutSeconds: 0), RunBody(timeoutSeconds: 601), RunBody(maxOutputBytes: 0)] {
                #expect(try await run(body, key: execOnly, in: replicas).status == .badRequest)
            }
        }
    }

    @Test("A run leaves audit events that name the API key, the command and its exit code")
    func recordsWhoRanWhat() async throws {
        try await withExecReplicas { replicas in
            let db = replicas.edge.db
            let user = try #require(try await User.find(replicas.fixture.userID, on: db))
            let key = try await user.generateAPIKey(on: db, name: "coding agent")
            let keyID = try #require(
                try await APIKey.query(on: db).filter(\.$name == "coding agent").first()
            ).requireID()

            async let response = run(RunBody(command: ["/bin/ls", "-la"]), key: key, in: replicas)
            let sessionID = try await start(in: replicas)
            try replicas.fixture.report(GuestExecExitMessage(sessionId: sessionID, exitCode: 2))
            #expect(try await response.status == .ok)

            await replicas.edge.audit.flush()
            let events = try await AuditEvent.query(on: db).filter(\.$eventType ~~ "sandbox.exec.").all()
            #expect(
                Set(events.map(\.eventType)) == [
                    "sandbox.exec.requested", "sandbox.exec.started", "sandbox.exec.ended",
                ])
            #expect(events.count == 3)
            for event in events {
                #expect(event.apiKeyID == keyID)
                #expect(event.userID == user.id)
                #expect(event.organizationID != nil)
                #expect(event.resourceType == "sandboxes")
                #expect(event.resourceID == replicas.fixture.sandboxID.uuidString)
                #expect(event.action == "sandbox:exec")
                #expect(event.metadata?["correlationID"] == sessionID)
                #expect(event.metadata?["argv"] == #"["/bin/ls","-la"]"#)
            }
            let ended = try #require(events.first { $0.eventType == "sandbox.exec.ended" })
            #expect(ended.metadata?["exitCode"] == "2")
        }
    }

    @Test("The audit events of a session name the key that asked for it, then the one that attached")
    func recordsWhoAttached() async throws {
        try await withExecReplicas { replicas in
            let db = replicas.edge.db
            let user = try #require(try await User.find(replicas.fixture.userID, on: db))
            let minting = try #require(try await APIKey.query(on: db).first()).requireID()
            let key = try await user.generateAPIKey(on: db, name: "another tool")
            let attaching = try #require(
                try await APIKey.query(on: db).filter(\.$name == "another tool").first()
            ).requireID()

            let session = try await replicas.fixture.mint(.sandbox, port: replicas.edgePort, on: replicas.edge)
                .content.decode(ExecMintResponse.self)
            let client = try await replicas.fixture.attach(
                session, key: key, port: replicas.edgePort, on: replicas.edge)
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecStart)
            try replicas.fixture.report(GuestExecStartedMessage(sessionId: session.sessionId))
            try replicas.fixture.report(GuestExecExitMessage(sessionId: session.sessionId, exitCode: 0))
            try await client.waitForClose()

            await replicas.edge.audit.flush()
            let events = try await AuditEvent.query(on: db).filter(\.$eventType ~~ "sandbox.exec.").all()
            #expect(
                Dictionary(events.map { ($0.eventType, $0.apiKeyID) }, uniquingKeysWith: { first, _ in first }) == [
                    "sandbox.exec.requested": minting, "sandbox.exec.started": attaching,
                    "sandbox.exec.ended": attaching,
                ])
        }
    }
}
