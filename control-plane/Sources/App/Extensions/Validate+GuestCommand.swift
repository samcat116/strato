import StratoShared
import Vapor

extension Validate {
    static func guestCommand(command: [String], env: [String: String]?, workingDir: String?) throws {
        guard !command.isEmpty else {
            throw Abort(.badRequest, reason: "'command' must be a non-empty array of strings")
        }
        try Validate.stringList(command, "command", maxEntries: 128)
        try Validate.stringMap(env, "env", maxEntries: 128)
        _ = try Validate.text(workingDir, "workingDir")
        guard !command[0].isEmpty else {
            throw Abort(.badRequest, reason: "The executable in 'command' must not be empty")
        }
        guard command.allSatisfy({ !$0.contains("\0") }) else {
            throw Abort(.badRequest, reason: "Entries in 'command' must not contain NUL characters")
        }
        if let env { try guestEnvironment(env) }
        guard workingDir?.contains("\0") != true else {
            throw Abort(.badRequest, reason: "'workingDir' must not contain NUL characters")
        }
    }

    /// Variables a guest can put in a process environment: `NAME=value`, ended
    /// by a NUL.
    static func guestEnvironment(_ env: [String: String]) throws {
        guard env.allSatisfy(isGuestVariable) else {
            throw Abort(
                .badRequest,
                reason:
                    "Environment keys must be non-empty and contain neither '=' nor NUL; values must not contain NUL"
            )
        }
    }

    static func isGuestVariable(_ key: String, _ value: String) -> Bool {
        !key.isEmpty && !key.contains("=") && !key.contains("\0") && !value.contains("\0")
    }

    /// Initial terminal size for an exec session, checked before any session
    /// capacity is reserved (STR-381). The guest decodes both as `u16`, so a
    /// value it cannot represent would mint a session whose first frame the
    /// guest refuses. Omitted dimensions take the guest default of 24x80.
    static func guestTerminalSize(rows: Int?, cols: Int?) throws {
        for (name, value) in [("rows", rows), ("cols", cols)] {
            guard let value else { continue }
            guard GuestExecFrame.terminalDimensions.contains(value) else {
                throw Abort(
                    .badRequest,
                    reason:
                        "'\(name)' must be between \(GuestExecFrame.terminalDimensions.lowerBound) and \(GuestExecFrame.terminalDimensions.upperBound), or omitted for the guest default"
                )
            }
        }
    }

    /// The whole exec request as the guest will read it (STR-381).
    ///
    /// Per-field limits do not bound this: the agent re-encodes the request
    /// with escaping (every `/` becomes `\/`) and adds an envelope, so a
    /// compact body under the API's 1 MiB cap can still exceed the guest's
    /// 1 MiB frame. Size the exact line the agent will send instead of adding
    /// up input lengths.
    static func guestExecFrame(
        command: [String], env: [String: String]?, workingDir: String?, tty: Bool, rows: Int?, cols: Int?
    ) throws {
        let bytes = GuestExecFrame.admissionLineBytes(
            argv: command, env: env, cwd: workingDir, tty: tty, rows: rows, cols: cols)
        guard bytes <= GuestExecFrame.maxLineBytes else {
            throw Abort(
                .badRequest,
                reason:
                    "The command, environment and working directory encode to \(bytes) bytes for the guest, over its limit of \(GuestExecFrame.maxLineBytes); JSON escaping counts, including each '/'"
            )
        }
    }
}
