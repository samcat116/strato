import Foundation
import NIOConcurrencyHelpers
import Vapor

/// One recorded piece of a sandbox command's input or output (STR-320): the
/// complete lines that arrived together, or part of a line that is too long.
struct SandboxExecLogLine: AgentLoggedResourceMessage {
    static var resourceKind: String { "sandbox_exec" }

    let sandboxID: String
    let sessionID: String
    /// `stdout`, `stderr` or `stdin`.
    let stream: String
    let timestamp: Date
    let text: String

    var owningResourceID: String { sandboxID }
    var retainedLogBytes: Int { sandboxID.utf8.count + sessionID.utf8.count + stream.utf8.count + text.utf8.count }
}

/// Copies what a sandbox command reads and prints to Loki, so it can be
/// reviewed after the session ends.
///
/// Lines that arrive together become one entry. They share an arrival time
/// anyway, and an entry for each would let a command that prints nothing but
/// line breaks keep the agent's connection busy.
///
/// Sessions with a terminal are not recorded: a terminal echoes what a person
/// types, passwords included. Who ran which command is in the audit log either
/// way. Like workload logs, a recording is best effort and never slows the
/// session down.
final class SandboxExecRecording: Sendable {
    /// stdout and stderr together, the most a run returns.
    static let outputLimit = GuestExecRunRequest.maxOutputBytes
    /// Enough for commands piped into a shell, without keeping uploaded files.
    static let inputLimit = 64 * 1024
    /// Small enough that the most entries one query returns fit in
    /// `LokiService.maxQueryResponseBytes`, also when each byte is escaped.
    static let entryLimit = 1024

    private struct State {
        /// Bytes after the last line break, by stream.
        var partial: [String: Data] = [:]
        var remainingOutput = outputLimit
        var remainingInput = inputLimit
        var stopped: Set<String> = []
        var lastTimestamp = Date.distantPast
        var finished = false
    }

    private let sandboxID: String
    private let sessionID: String
    private let sink: @Sendable (SandboxExecLogLine) -> Void
    private let state = NIOLockedValueBox(State())

    init(sandboxID: String, sessionID: String, sink: @escaping @Sendable (SandboxExecLogLine) -> Void) {
        self.sandboxID = sandboxID
        self.sessionID = sessionID
        self.sink = sink
    }

    func append(_ data: Data, stream: String, now: Date = Date()) {
        state.withLockedValue { state in
            guard !state.finished, !data.isEmpty, !state.stopped.contains(stream) else { return }
            let isInput = stream == "stdin"
            // Input often answers what was printed last, such as a prompt
            // without a line break, so that has to come first.
            if isInput { emitPartials(now: now, &state) }
            let remaining = isInput ? state.remainingInput : state.remainingOutput
            let accepted = data.prefix(remaining)
            if isInput { state.remainingInput -= accepted.count } else { state.remainingOutput -= accepted.count }

            var buffer = state.partial.removeValue(forKey: stream) ?? Data()
            buffer.append(accepted)
            // A slice, so that the entries don't each copy the rest.
            var rest = buffer[...]
            while let end = Self.entryEnd(in: rest) {
                emit(rest.prefix(end.length), stream: stream, now: now, &state)
                rest = rest.dropFirst(end.length + end.separator)
            }
            if accepted.count < data.count {
                if !rest.isEmpty { emit(rest, stream: stream, now: now, &state) }
                emit(
                    Data("[Recording stopped: too much \(isInput ? "input" : "output")]".utf8), stream: stream,
                    now: now, &state)
                state.stopped.insert(stream)
            } else if !rest.isEmpty {
                state.partial[stream] = Data(rest)
            }
        }
    }

    /// Write out unfinished lines. Later data is ignored.
    func finish(now: Date = Date()) {
        state.withLockedValue { state in
            guard !state.finished else { return }
            state.finished = true
            emitPartials(includingInput: true, now: now, &state)
        }
    }

    private func emitPartials(includingInput: Bool = false, now: Date, _ state: inout State) {
        for (stream, buffer) in state.partial.sorted(by: { $0.key < $1.key })
        where includingInput || stream != "stdin" {
            emit(buffer, stream: stream, now: now, &state)
            state.partial[stream] = nil
        }
    }

    /// Where the lines that fit in one entry end, and how many separator bytes
    /// follow. A line that is longer is cut between two characters.
    private static func entryEnd(in buffer: Data) -> (length: Int, separator: Int)? {
        let head = buffer.prefix(entryLimit + 1)
        if let newline = head.lastIndex(of: UInt8(ascii: "\n")) {
            return (newline - buffer.startIndex, 1)
        }
        guard buffer.count > entryLimit else { return nil }
        var length = entryLimit
        // A UTF-8 character has at most three continuation bytes (10xxxxxx).
        while length > entryLimit - 3, buffer[buffer.startIndex + length] & 0xC0 == 0x80 { length -= 1 }
        return (length, 0)
    }

    private func emit(_ bytes: Data, stream: String, now: Date, _ state: inout State) {
        // Loki orders entries by time, so no two share one.
        let timestamp = max(now, state.lastTimestamp.addingTimeInterval(0.000_002))
        state.lastTimestamp = timestamp
        var text = String(decoding: bytes, as: UTF8.self)
        if bytes.contains(UInt8(ascii: "\r")) {
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
            if text.hasSuffix("\r") { text.removeLast() }
        }
        sink(
            SandboxExecLogLine(
                sandboxID: sandboxID, sessionID: sessionID, stream: stream, timestamp: timestamp, text: text))
    }
}

typealias SandboxExecLogIngestor = AgentLogIngestor<SandboxExecLogLine>

extension Application {
    private struct SandboxExecLogIngestorKey: StorageKey, LockKey {
        typealias Value = SandboxExecLogIngestor
    }

    var sandboxExecLogIngestorIfCreated: SandboxExecLogIngestor? { storage[SandboxExecLogIngestorKey.self] }

    /// Separate from workload logs, so a command that floods its output only
    /// sheds lines of other commands.
    var sandboxExecLogIngestor: SandboxExecLogIngestor {
        lazyService(SandboxExecLogIngestorKey.self) {
            let lokiService = self.lokiService
            return SandboxExecLogIngestor(
                logger: logger,
                // The session manager already matched the agent to the session.
                checkOwnership: { _, _ in true },
                push: { try await lokiService.pushSandboxExecLogs($0) })
        }
    }

    /// Nil when the deployment has no Loki to record to.
    func recordSandboxExec(sandboxID: String, sessionID: String, agentKey: String) -> SandboxExecRecording? {
        guard lokiEnabled else { return nil }
        let ingestor = sandboxExecLogIngestor
        return SandboxExecRecording(sandboxID: sandboxID, sessionID: sessionID) { line in
            ingestor.enqueue(line, fromAgentKey: agentKey)
        }
    }
}
