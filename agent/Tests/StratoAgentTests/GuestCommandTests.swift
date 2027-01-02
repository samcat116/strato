import Foundation
import Logging
import Testing

@testable import StratoAgentCore

@Suite("Short commands in a VM")
struct GuestCommandTests {
    private actor Connection: GuestLineConnection {
        private var answers: [String]
        private let delay: Duration
        private(set) var requests: [String] = []
        private(set) var isClosed = false

        init(_ answers: [String], delay: Duration = .zero) {
            self.answers = answers
            self.delay = delay
        }
        func write(_ data: Data) { requests.append(String(decoding: data, as: UTF8.self)) }
        func nextLine(timeout: TimeInterval?) async throws -> String? {
            try await Task.sleep(for: delay)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
        func close() { isClosed = true }
    }

    private static let started = #"{"type":"exec_started","nonce":"n"}"#
    private static let output = #"{"type":"output","nonce":"n","stream":"stdout","data":"eA=="}"#

    private func run(_ connection: Connection, timeout: Duration = .seconds(60)) async throws {
        try await GuestCommand.run(
            in: VMGuestExecPlacement(vmId: "vm", vsockCID: 7), timeout: timeout, logger: Logger(label: "test")
        ) { cid, port, _, _ in
            #expect(cid == 7 && port == VMExecSessionManager.guestAgentPort)
            return connection
        } argv: {
            ["date", "-u"]
        }
    }

    @Test("The Strato guest agent runs a command to its end")
    func stratoAgent() async throws {
        let connection = Connection([Self.started, Self.output, #"{"type":"exec_exit","nonce":"n","exit_code":0}"#])
        try await run(connection)
        let requests = await connection.requests
        #expect(requests.count == 1 && requests[0].contains(#""argv":["date","-u"]"#))
        #expect(await connection.isClosed)
    }

    @Test("A command that failed is told from an agent that went away")
    func stratoAgentFailures() async {
        let failed = Connection([Self.started, #"{"type":"exec_exit","nonce":"n","exit_code":1}"#])
        await #expect(throws: GuestCommand.Failure.exit(command: "date", code: 1)) { try await run(failed) }
        let gone = Connection([Self.started])
        await #expect {
            try await run(gone)
        } throws: {
            if case .guestAgentNotResponding = $0 as? VMExecBridgeError { true } else { false }
        }
        #expect(await failed.isClosed)
        #expect(await gone.isClosed)
    }

    @Test("Answers that keep coming don't extend the time a command has")
    func oneDeadline() async {
        let chatty = Connection(
            [Self.started] + Array(repeating: Self.output, count: 30), delay: .milliseconds(50))
        await #expect {
            try await run(chatty, timeout: .milliseconds(200))
        } throws: {
            if case .guestAgentNotResponding = $0 as? VMExecBridgeError { true } else { false }
        }
        #expect(await chatty.isClosed)
    }

    @Test("A guest can't crash the agent with an impossible signal")
    func impossibleSignal() async {
        var answers = [#"{"return":{"pid":1}}"#, #"{"return":{"exited":true,"signal":\#(Int.max)}}"#]
        await #expect(throws: GuestCommand.Failure.exit(command: "date", code: nil)) {
            try await GuestCommand.runThroughQEMUAgent(["date"], timeout: .seconds(5)) { _ in answers.removeFirst() }
        }
    }

    @Test("QEMU's guest agent is asked until the command ended", arguments: [0, 1])
    func qemuAgent(code: Int) async throws {
        var answers = [
            #"{"return":{"pid":42}}"#, #"{"return":{"exited":false}}"#,
            #"{"return":{"exited":true,"exitcode":\#(code)}}"#,
        ]
        var commands: [NSDictionary] = []
        let result = await Result {
            try await GuestCommand.runThroughQEMUAgent(["date", "-u"], timeout: .seconds(5)) { command in
                commands.append(try #require(JSONSerialization.jsonObject(with: Data(command.utf8)) as? NSDictionary))
                return answers.removeFirst()
            }
        }
        #expect(
            commands == [
                ["execute": "guest-exec", "arguments": ["path": "date", "arg": ["-u"]]],
                ["execute": "guest-exec-status", "arguments": ["pid": 42]],
                ["execute": "guest-exec-status", "arguments": ["pid": 42]],
            ])
        switch result {
        case .success: #expect(code == 0)
        case .failure(let error): #expect(error as? GuestCommand.Failure == .exit(command: "date", code: code))
        }
    }
}

extension Result where Failure == any Error {
    fileprivate init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
