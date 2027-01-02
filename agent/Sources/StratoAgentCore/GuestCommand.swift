import Foundation
import Logging

/// Runs one short command in a VM and waits for its end, without keeping its output.
/// Commands of users go through `VMExecSessionManager`.
public enum GuestCommand {
    public enum Failure: Error, Equatable, LocalizedError {
        case exit(command: String, code: Int)
        case unexpectedAnswer

        public var errorDescription: String? {
            switch self {
            case .exit(let command, let code): "'\(command)' ended with exit code \(code)"
            case .unexpectedAnswer: "the guest agent gave an unexpected answer"
            }
        }
    }

    /// Runs `argv` through the Strato guest agent. `timeout` counts for the
    /// connection and for each answer.
    public static func run(
        _ argv: [String], in placement: VMGuestExecPlacement, timeout: TimeInterval, logger: Logger,
        connector: VMExecSessionManager.Connector = { cid, port, timeout, logger in
            try await HostVsockConnection.connect(cid: cid, port: port, timeout: timeout, logger: logger)
        }
    ) async throws {
        func silent(_ detail: String) -> VMExecBridgeError {
            .guestAgentNotResponding(vmId: placement.vmId, detail: detail)
        }
        let connection: any GuestLineConnection
        do {
            connection = try await connector(
                placement.vsockCID, VMExecSessionManager.guestAgentPort, timeout, logger)
        } catch {
            throw silent(error.localizedDescription)
        }
        do {
            try await finish(argv, on: connection, timeout: timeout, silent: silent)
            await connection.close()
        } catch {
            await connection.close()
            if error is Failure || error is GuestControlError || error is VMExecBridgeError { throw error }
            throw silent(error.localizedDescription)
        }
    }

    private static func finish(
        _ argv: [String], on connection: any GuestLineConnection, timeout: TimeInterval,
        silent: (String) -> VMExecBridgeError
    ) async throws {
        try await connection.write(GuestControlProtocol.Request.exec(.init(argv: argv)).encodedLine())
        // A command that says more than this isn't a short one.
        for _ in 0..<32 {
            guard let line = try await connection.nextLine(timeout: timeout) else {
                throw silent("connection closed before the command ended")
            }
            switch try GuestControlProtocol.Response.decode(line: line) {
            case .execStarted, .output: continue
            case .execExit(_, 0): return
            case .execExit(_, let code): throw Failure.exit(command: argv[0], code: code)
            case .error(_, let message): throw GuestControlError.guestError(message)
            default: throw Failure.unexpectedAnswer
            }
        }
        throw Failure.unexpectedAnswer
    }

    // MARK: - QEMU's guest agent

    /// Runs `argv` through QEMU's guest agent, to which `send` passes a command and
    /// returns the answer. That agent starts a command and has to be asked for its end.
    public static func runThroughQEMUAgent(
        _ argv: [String], timeout: Duration, send: (String) async throws -> String?
    ) async throws {
        struct Start: Encodable {
            struct Arguments: Encodable {
                let path: String
                let arg: [String]
            }
            let execute = "guest-exec"
            let arguments: Arguments
        }
        struct Started: Decodable { let pid: Int }
        struct Ask: Encodable {
            struct Arguments: Encodable { let pid: Int }
            let execute = "guest-exec-status"
            let arguments: Arguments
        }
        struct Status: Decodable {
            let exited: Bool
            let exitcode: Int?
            let signal: Int?
        }
        struct Answer<Value: Decodable>: Decodable { let `return`: Value }

        func ask<Value: Decodable>(_ command: some Encodable, _: Value.Type) async throws -> Value {
            let text = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
            guard let answer = try await send(text),
                let value = try? JSONDecoder().decode(Answer<Value>.self, from: Data(answer.utf8))
            else { throw Failure.unexpectedAnswer }
            return value.return
        }

        let started = try await ask(
            Start(arguments: .init(path: argv[0], arg: Array(argv.dropFirst()))), Started.self)
        let end = ContinuousClock.now + timeout
        while true {
            let status = try await ask(Ask(arguments: .init(pid: started.pid)), Status.self)
            if status.exited {
                let code = status.exitcode ?? 128 + (status.signal ?? 0)
                guard code == 0 else { throw Failure.exit(command: argv[0], code: code) }
                return
            }
            guard ContinuousClock.now < end else {
                throw HypervisorServiceError.timeout("'\(argv[0])' in the guest")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
