import Foundation
import NIOConcurrencyHelpers

/// What a client has sent to its exec session and the agent has not taken yet.
///
/// Input for an agent on another replica waits for that replica to acknowledge
/// each message, so a client can send faster than the agent takes it. Frames
/// that wait are joined, which lets the sender catch up. What can't be joined
/// away is bounded like the output of a session: dropping input would corrupt
/// it, so a client that overruns the limit loses its session.
final class ExecInputQueue: Sendable {
    enum Item: Equatable {
        case data(Data)
        case resize(rows: Int, cols: Int)
        case eof
    }

    enum Admission: Equatable {
        /// The queue was idle: its reader has to be told.
        case wake
        case queued
        case overflow
    }

    /// The most a guest accepts in one message.
    static let messageBytes = 64 * 1024

    private struct State {
        var chunks: [Data] = []
        var bytes = 0
        var resize: (rows: Int, cols: Int)?
        var eof = false
        /// The reader was told and has not found the queue empty since.
        var awake = false
        var closed = false

        mutating func wake() -> Admission {
            defer { awake = true }
            return awake ? .queued : .wake
        }
    }

    private let admission: InteractiveSessionAdmission
    private let state = NIOLockedValueBox(State())

    init(admission: InteractiveSessionAdmission) {
        self.admission = admission
    }

    func append(_ data: Data) -> Admission {
        state.withLockedValue { state in
            guard !state.closed, !data.isEmpty else { return .queued }
            guard data.count <= admission.limits.sessionBytes - state.bytes, admission.reserveBytes(data.count) else {
                return .overflow
            }
            state.bytes += data.count
            var rest = data[...]
            if let last = state.chunks.last, last.count < Self.messageBytes {
                let joined = rest.prefix(Self.messageBytes - last.count)
                state.chunks[state.chunks.count - 1].append(joined)
                rest = rest.dropFirst(joined.count)
            }
            while !rest.isEmpty {
                state.chunks.append(Data(rest.prefix(Self.messageBytes)))
                rest = rest.dropFirst(Self.messageBytes)
            }
            return state.wake()
        }
    }

    /// Only the latest size matters, so it replaces one that still waits.
    func resize(rows: Int, cols: Int) -> Admission {
        state.withLockedValue { state in
            guard !state.closed else { return .queued }
            state.resize = (rows, cols)
            return state.wake()
        }
    }

    func appendEOF() -> Admission {
        state.withLockedValue { state in
            guard !state.closed else { return .queued }
            state.eof = true
            return state.wake()
        }
    }

    /// The next message for the agent, or nil until the next `wake`.
    func next() -> Item? {
        state.withLockedValue { state in
            if let size = state.resize {
                state.resize = nil
                return .resize(rows: size.rows, cols: size.cols)
            }
            if !state.chunks.isEmpty {
                let chunk = state.chunks.removeFirst()
                state.bytes -= chunk.count
                admission.releaseBytes(chunk.count)
                return .data(chunk)
            }
            if state.eof {
                state.eof = false
                return .eof
            }
            state.awake = false
            return nil
        }
    }

    /// Drop what waits and accept nothing more. After a message that may not
    /// have arrived, anything later would leave a hole in the guest's input.
    func close() {
        state.withLockedValue { state in
            admission.releaseBytes(state.bytes)
            state = State(closed: true)
        }
    }
}
