import Foundation
import NIOConcurrencyHelpers

/// Collects what one command printed, for a caller that wants the result
/// instead of a live stream (STR-315).
///
/// stdout and stderr share one byte limit. Output past it is dropped and
/// flagged, and the command keeps running, so the caller still gets its exit
/// code.
final class GuestExecCapture: Sendable {
    enum Event: Sendable {
        /// The start could not be delivered, or its delivery wasn't confirmed.
        case startFailed(any Error)
        /// The process runs and accepts input.
        case started
        /// The end of its input didn't reach it.
        case inputFailed
        case exited(code: Int)
        /// The agent says that nothing runs, and there is no exit code.
        case closed(reason: String)
        /// The agent was lost, which says nothing about the command.
        case lost(reason: String)
        /// The command must stop, usually because its time is up. An ending
        /// event may still follow.
        case stopDue
    }

    struct Output: Sendable {
        var stdout = Data()
        var stderr = Data()
        var truncated = false
    }

    let outputLimit: Int
    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let collected = NIOLockedValueBox(Output())

    init(outputLimit: Int) {
        self.outputLimit = outputLimit
        (events, continuation) = AsyncStream.makeStream(of: Event.self)
    }

    var output: Output { collected.withLockedValue { $0 } }

    func append(_ data: Data, stream: String) {
        collected.withLockedValue { output in
            let remaining = outputLimit - output.stdout.count - output.stderr.count
            if data.count > remaining { output.truncated = true }
            guard remaining > 0 else { return }
            if stream == "stderr" {
                output.stderr.append(data.prefix(remaining))
            } else {
                output.stdout.append(data.prefix(remaining))
            }
        }
    }

    func started() { continuation.yield(.started) }

    func inputFailed() { continuation.yield(.inputFailed) }

    func stopIsDue() { continuation.yield(.stopDue) }

    /// Only the first ending counts.
    func finish(_ event: Event) {
        continuation.yield(event)
        continuation.finish()
    }

    /// Stop waiting. `events` ends without an ending event.
    func stopWaiting() { continuation.finish() }
}
