import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// What a client has sent to its exec session and the agent has not taken yet.
///
/// Input for an agent on another replica waits for that replica to acknowledge
/// each message, so a client can send faster than the agent takes it. Frames
/// that wait next to each other are joined, which lets the sender catch up.
/// They are never reordered: a terminal application has to see a key press at
/// the window size it was typed under. What can't be joined away is bounded
/// like the output of a session: dropping input would corrupt it, so a client
/// that overruns the limit loses its session.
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

    /// What a waiting resize or end of input counts toward the limit, so that
    /// a client can't grow the queue with messages that carry no input.
    static let controlBytes = 64

    private struct State {
        var items = CircularBuffer<Item>()
        var bytes = 0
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
            guard reserve(data.count, in: &state) else { return .overflow }
            var rest = data[...]
            if case .data(var last) = state.items.last, last.count < Self.messageBytes {
                state.items.removeLast()
                let joined = rest.prefix(Self.messageBytes - last.count)
                last.append(joined)
                state.items.append(.data(last))
                rest = rest.dropFirst(joined.count)
            }
            while !rest.isEmpty {
                state.items.append(.data(Data(rest.prefix(Self.messageBytes))))
                rest = rest.dropFirst(Self.messageBytes)
            }
            return state.wake()
        }
    }

    /// Replaces a size that still waits, unless input was sent in between.
    func resize(rows: Int, cols: Int) -> Admission {
        state.withLockedValue { state in
            guard !state.closed else { return .queued }
            if case .resize = state.items.last {
                state.items.removeLast()
            } else {
                guard reserve(Self.controlBytes, in: &state) else { return .overflow }
            }
            state.items.append(.resize(rows: rows, cols: cols))
            return state.wake()
        }
    }

    func appendEOF() -> Admission {
        state.withLockedValue { state in
            guard !state.closed, state.items.last != .eof else { return .queued }
            guard reserve(Self.controlBytes, in: &state) else { return .overflow }
            state.items.append(.eof)
            return state.wake()
        }
    }

    /// The next message for the agent, or nil until the next `wake`.
    func next() -> Item? {
        state.withLockedValue { state in
            guard let item = state.items.popFirst() else {
                state.awake = false
                return nil
            }
            let bytes =
                switch item {
                case .data(let data): data.count
                case .resize, .eof: Self.controlBytes
                }
            state.bytes -= bytes
            admission.releaseBytes(bytes)
            return item
        }
    }

    private func reserve(_ bytes: Int, in state: inout State) -> Bool {
        guard bytes <= admission.limits.sessionBytes - state.bytes, admission.reserveBytes(bytes) else { return false }
        state.bytes += bytes
        return true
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
