import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// Guest exec with the client on one control-plane replica and the agent's
/// socket on another (STR-316): two real servers over one database and one
/// coordination store, with a real agent socket and a real client socket.
@Suite("Guest Exec Across Replicas", .serialized, .postgresFixture)
struct GuestExecMultiReplicaTests {

    enum Replica: CaseIterable, Sendable { case edge, holder }

    private func openSession(
        _ kind: GuestResourceKind = .sandbox, in replicas: ExecReplicas
    ) async throws -> (session: ExecMintResponse, client: ExecWSClient) {
        let session = try await replicas.fixture.mint(kind, port: replicas.edgePort, on: replicas.edge)
            .content.decode(ExecMintResponse.self)
        let client = try await replicas.fixture.attach(session, port: replicas.edgePort, on: replicas.edge)
        #expect(try await replicas.fixture.nextForAgent().type == .guestExecStart)
        try replicas.fixture.report(GuestExecStartedMessage(sessionId: session.sessionId))
        #expect(try await client.nextControlFrame().type == "ready")
        return (session, client)
    }

    @Test(
        "Mint and attach work on any replica, for sandboxes and VMs",
        arguments: [GuestResourceKind.sandbox, .virtualMachine].flatMap { kind in
            Replica.allCases.flatMap { mint in Replica.allCases.map { (kind, mint, $0) } }
        })
    func anyReplicaServesExec(kind: GuestResourceKind, mint: Replica, attach: Replica) async throws {
        try await withExecReplicas { replicas in
            let fixture = replicas.fixture
            let ports: [Replica: Int] = [.edge: replicas.edgePort, .holder: replicas.holderPort]
            let minted = try await fixture.mint(kind, port: ports[mint]!, on: replicas.edge)
            try #require(minted.status == .created)
            let session = try minted.content.decode(ExecMintResponse.self)
            let client = try await fixture.attach(session, port: ports[attach]!, on: replicas.edge)

            let start = try await fixture.nextForAgent().decode(as: GuestExecStartMessage.self)
            #expect(start.sessionID == session.sessionId)
            #expect(start.resourceKind == kind)
            try fixture.report(GuestExecStartedMessage(sessionId: session.sessionId))
            #expect(try await client.nextControlFrame().type == "ready")

            client.send(binary: Data("in".utf8))
            let input = try await fixture.nextForAgent().decode(as: GuestExecInputMessage.self)
            #expect(input.rawData == Data("in".utf8))
            client.send(text: #"{"type":"resize","cols":120,"rows":40}"#)
            let resize = try await fixture.nextForAgent().decode(as: GuestExecResizeMessage.self)
            #expect(resize.cols == 120)
            client.send(text: #"{"type":"stdin_eof"}"#)
            let eof = try await fixture.nextForAgent().decode(as: GuestExecInputMessage.self)
            #expect(eof.eof)

            for (stream, tag, text) in [("stdout", UInt8(1), "out"), ("stderr", 2, "err")] {
                try fixture.report(
                    GuestExecOutputMessage(sessionId: session.sessionId, stream: stream, rawData: Data(text.utf8)))
                #expect(try await client.nextFrame() == .binary(Data([tag]) + Data(text.utf8)))
            }
            try fixture.report(GuestExecExitMessage(sessionId: session.sessionId, exitCode: 7))
            let exit = try await client.nextControlFrame()
            #expect(exit.type == "exit")
            #expect(exit.exitCode == 7)
            try await client.waitForClose()

            if kind == .virtualMachine {
                // The client is told first, then the session's row goes.
                let deadline = ContinuousClock.now + .seconds(10)
                var rows = try await VMExecSessionLimits.list(vmID: fixture.vmID, on: replicas.edge.db)
                while !rows.isEmpty, .now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                    rows = try await VMExecSessionLimits.list(vmID: fixture.vmID, on: replicas.edge.db)
                }
                #expect(rows.isEmpty)
            }
        }
    }

    @Test("A burst of output arrives complete and in order, then the exit code")
    func relayedOutputKeepsOrder() async throws {
        try await withExecReplicas { replicas in
            let (session, client) = try await openSession(in: replicas)
            var expected = Data()
            for index in 0..<400 {
                let chunk = Data("line \(index) ".utf8) + Data(repeating: UInt8(index % 251), count: 3000)
                expected.append(chunk)
                try replicas.fixture.report(
                    GuestExecOutputMessage(sessionId: session.sessionId, stream: "stdout", rawData: chunk))
            }
            try replicas.fixture.report(GuestExecExitMessage(sessionId: session.sessionId, exitCode: 0))

            var received = Data()
            var exitCode: Int?
            while exitCode == nil {
                switch try await client.nextFrame() {
                case .binary(let data): received.append(data.dropFirst())
                case .text(let text):
                    let frame = try JSONDecoder().decode(ExecWSClient.ControlFrame.self, from: Data(text.utf8))
                    try #require(frame.type == "exit", "\(text)")
                    exitCode = frame.exitCode
                }
            }
            #expect(received == expected)
            #expect(exitCode == 0)
        }
    }

    @Test(
        "Two clients attaching at once start the command once",
        arguments: [GuestResourceKind.sandbox, .virtualMachine], Replica.allCases)
    func onlyOneClientWinsTheAttach(kind: GuestResourceKind, second: Replica) async throws {
        try await withExecReplicas { replicas in
            let fixture = replicas.fixture
            let session = try await fixture.mint(kind, port: replicas.edgePort, on: replicas.edge)
                .content.decode(ExecMintResponse.self)
            let secondPort = second == .edge ? replicas.edgePort : replicas.holderPort
            async let client1 = fixture.attach(session, port: replicas.edgePort, on: replicas.edge)
            async let client2 = fixture.attach(session, port: secondPort, on: replicas.edge)
            let clients = try await [client1, client2]

            #expect(try await fixture.nextForAgent().type == .guestExecStart)
            try fixture.report(GuestExecStartedMessage(sessionId: session.sessionId))
            var types: [String] = []
            for client in clients { types.append(try await client.nextControlFrame().type) }
            #expect(types.sorted() == ["error", "ready"])
            if kind == .virtualMachine {
                // The refused client leaves the other one's presence alone.
                let live = try await VMExecSessionLimits.list(vmID: fixture.vmID, on: replicas.edge.db)
                #expect(live.map(\.sessionId) == [UUID(uuidString: session.sessionId)])
            }

            // The next thing the agent hears is the close, not a second start.
            for client in clients { try? await client.close() }
            #expect(try await fixture.nextForAgent().type == .guestExecClose)
        }
    }

    @Test("A client that leaves stops the command on the agent")
    func clientDisconnectReachesAgent() async throws {
        try await withExecReplicas { replicas in
            let (session, client) = try await openSession(in: replicas)
            try await client.close()
            let close = try await replicas.fixture.nextForAgent().decode(as: GuestExecCloseMessage.self)
            #expect(close.sessionID == session.sessionId)
        }
    }

    @Test("An agent that disconnects ends the client's session on the other replica")
    func agentDisconnectReachesClient() async throws {
        try await withExecReplicas { replicas in
            let (_, client) = try await openSession(.virtualMachine, in: replicas)
            try await replicas.fixture.agent.close()
            #expect(try await client.nextControlFrame().type == "error")
            try await client.waitForClose()
        }
    }

    @Test("A client's replica that stops renewing leaves no command running")
    func unrenewedSessionStopsOnAgent() async throws {
        try await withExecReplicas { replicas in
            let (session, client) = try await openSession(in: replicas)

            // A renewal keeps it past the first deadline.
            await replicas.edge.agentSessionRelay.maintain()
            await replicas.holder.agentSessionRelay.maintain(now: .now + .seconds(50))
            #expect(replicas.edge.agentSessionRelay.isRemote(session.sessionId))

            await replicas.holder.agentSessionRelay.maintain(now: .now + AgentSessionRelay.leaseDuration)
            let close = try await replicas.fixture.nextForAgent().decode(as: GuestExecCloseMessage.self)
            #expect(close.sessionID == session.sessionId)

            // The client's replica finds out at its next renewal.
            await replicas.edge.agentSessionRelay.maintain()
            #expect(try await client.nextControlFrame().type == "error")
            try await client.waitForClose()
        }
    }

    @Test(
        "Input or a resize that can't be delivered ends the session",
        arguments: [
            WSFrame.binary(Data("rm -rf cache\n".utf8)), .text(#"{"type":"resize","cols":1,"rows":1}"#),
        ]
    )
    func undeliveredInputEndsSession(frame: WSFrame) async throws {
        try await withExecReplicas { replicas in
            let (_, client) = try await openSession(in: replicas)
            // The replica with the agent forgets the session.
            await replicas.holder.agentSessionRelay.maintain(now: .now + AgentSessionRelay.leaseDuration)
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)

            switch frame {
            case .binary(let data): client.send(binary: data)
            case .text(let text): client.send(text: text)
            }
            #expect(try await client.nextControlFrame().type == "error")
            try await client.waitForClose()
        }
    }

    @Test("A burst of input arrives complete and in order, then its end")
    func relayedInputKeepsOrder() async throws {
        try await withExecReplicas { replicas in
            let (_, client) = try await openSession(in: replicas)
            var expected = Data()
            for index in 0..<200 {
                let chunk = Data("line \(index) ".utf8) + Data(repeating: UInt8(index % 251), count: 9000)
                expected.append(chunk)
                client.send(binary: chunk)
            }
            client.send(text: #"{"type":"stdin_eof"}"#)

            var received = Data()
            while true {
                let input = try await replicas.fixture.nextForAgent().decode(as: GuestExecInputMessage.self)
                if let data = input.rawData { received.append(data) }
                if input.eof { break }
            }
            #expect(received == expected)
        }
    }

    @Test("Output that outruns the relay ends the session instead of losing bytes")
    func relayOverflowEndsSession() async throws {
        try await withExecReplicas { replicas in
            replicas.holder.interactiveSessionAdmission = InteractiveSessionAdmission(
                limits: InteractiveOutputLimits(
                    sessionBytes: 1024, sessionFrames: 8, replicaBytes: 4096, replicaSessions: 8),
                logger: replicas.holder.logger)
            let (session, client) = try await openSession(in: replicas)
            try replicas.fixture.report(
                GuestExecOutputMessage(
                    sessionId: session.sessionId, stream: "stdout", rawData: Data(repeating: 0x61, count: 2048)))
            #expect(try await replicas.fixture.nextForAgent().type == .guestExecClose)
            #expect(try await client.nextControlFrame().type == "error")
            try await client.waitForClose()
        }
    }

    @Test("Small outputs that wait are joined without swapping the two streams")
    func joinedOutputKeepsStreamOrder() async throws {
        try await withExecReplicas { replicas in
            let (session, client) = try await openSession(in: replicas)
            var expected: [UInt8] = []
            for index in 0..<900 {
                // Two of stdout, then one of stderr.
                let isError = index % 3 == 2
                let output = GuestExecOutputMessage(
                    sessionId: session.sessionId, stream: isError ? "stderr" : "stdout",
                    rawData: Data([UInt8(index % 251)]))
                try await replicas.holder.guestExecSessionManager.handleAgentMessage(
                    MessageEnvelope(message: output), fromAgentKey: replicas.fixture.agentKey)
                expected += [isError ? 2 : 1, UInt8(index % 251)]
            }
            // Spell every byte out with its stream again, whatever was joined.
            var received: [UInt8] = []
            var frames = 0
            while received.count < expected.count {
                guard case .binary(let frame) = try await client.nextFrame(), let tag = frame.first else { continue }
                for byte in frame.dropFirst() { received += [tag, byte] }
                frames += 1
            }
            #expect(received == expected)
            #expect(frames < 900)
        }
    }

    @Test("Another agent cannot write into a relayed session")
    func otherAgentIsIgnored() async throws {
        try await withExecReplicas { replicas in
            let (session, client) = try await openSession(in: replicas)
            let forged = try MessageEnvelope(
                message: GuestExecOutputMessage(
                    sessionId: session.sessionId, stream: "stdout", rawData: Data("forged".utf8)))
            #expect(
                replicas.holder.agentSessionRelay.forward(
                    sessionID: session.sessionId, agentKey: "spiffe://strato.local/agent/other", forged))
            try replicas.fixture.report(
                GuestExecOutputMessage(sessionId: session.sessionId, stream: "stdout", rawData: Data("real".utf8)))
            #expect(try await client.nextFrame() == .binary(Data([1]) + Data("real".utf8)))
        }
    }

    @Test("Exec is refused when no replica holds the agent")
    func disconnectedAgentIsRefused() async throws {
        try await withExecReplicas { replicas in
            await replicas.holder.replicaBridge.clearRoute(agentKey: replicas.fixture.agentKey)
            let refused = try await replicas.fixture.mint(.sandbox, port: replicas.edgePort, on: replicas.edge)
            #expect(refused.status == .serviceUnavailable)
        }
    }
}
