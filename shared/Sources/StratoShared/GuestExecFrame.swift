import Foundation

/// The host-to-guest `exec` request line, shared by the agent that writes it
/// and the control plane that admits it (STR-381).
///
/// Admission used to check each field on its own: argument count, value
/// lengths, NUL bytes. None of that bounds the line the guest finally reads.
/// The agent re-encodes the request with Foundation's default `JSONEncoder`,
/// which escapes every `/` as `\/`, and adds the request envelope and a
/// newline, so a compact HTTP body well under the API's own 1 MiB cap can
/// encode past the guest's 1 MiB frame. The guest then drops the line after
/// the session has already taken capacity. The control plane encodes the
/// line with the same function the agent uses and checks the result.
public enum GuestExecFrame {
    /// The guest's ceiling for one request line, trailing newline included:
    /// `MAX_REQUEST_LINE_BYTES` in `sandbox-guest/init/src/protocol.rs`. It
    /// applies on the sandbox channel and the VM channel alike. Only guest
    /// configuration convergence frames have a larger budget.
    public static let maxLineBytes = 1 << 20

    /// Terminal rows and columns the guest can represent. Its decoder reads
    /// both as `u16`, so anything outside `0...65535` fails to decode. Zero is
    /// refused too: a zero-sized PTY is not a terminal anyone can use, and
    /// every first-party client already refuses to send one. Omit a dimension
    /// to get the guest default (24 rows, 80 columns).
    public static let terminalDimensions: ClosedRange<Int> = 1...Int(UInt16.max)

    /// The exact newline-terminated line the agent writes to start an exec
    /// session in a guest.
    public static func execLine(
        argv: [String],
        env: [String: String]?,
        cwd: String?,
        tty: Bool,
        rows: Int?,
        cols: Int?,
        sessionId: UUID?
    ) -> Data {
        terminatedLine(
            ExecRequestLine(
                sessionId: sessionId, argv: argv, env: env, cwd: cwd, tty: tty, rows: rows, cols: cols))
    }

    /// The size `execLine` will have once the agent sends it. Admission runs
    /// before a session id exists, so this counts one: a newer guest receives
    /// it, and a UUID always encodes to the same length.
    public static func admissionLineBytes(
        argv: [String], env: [String: String]?, cwd: String?, tty: Bool, rows: Int?, cols: Int?
    ) -> Int {
        execLine(
            argv: argv, env: env, cwd: cwd, tty: tty, rows: rows, cols: cols,
            sessionId: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        ).count
    }

    /// Key names are the wire contract with the guest's serde decoder, which
    /// does not care about order (Foundation does not promise one).
    /// Optionals are omitted when nil, matching the guest's defaults.
    private struct ExecRequestLine: Encodable {
        let type = "exec"
        let sessionId: UUID?
        let argv: [String]
        let env: [String: String]?
        let cwd: String?
        let tty: Bool
        let rows: Int?
        let cols: Int?

        enum CodingKeys: String, CodingKey {
            case type
            case sessionId = "session_id"
            case argv
            case env
            case cwd
            case tty
            case rows
            case cols
        }
    }

    /// A flat struct of strings, string maps and integers cannot fail to
    /// encode. If that ever breaks, an empty object is an invalid exec the
    /// guest refuses cleanly, which is better than crashing the host.
    private static func terminatedLine(_ value: some Encodable) -> Data {
        var line = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        line.append(0x0A)
        return line
    }
}
