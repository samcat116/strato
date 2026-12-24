import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

@testable import StratoAgentSPIFFE

/// Publishes whatever a test sets, the way the issuer does.
final class FakeGuestCredentialSource: GuestCredentialSource {
    private struct State {
        var current: [GuestWorkload: GuestCredentialState] = [:]
        var subscribers: [GuestWorkload: [AsyncStream<GuestCredentialState>.Continuation]] = [:]
    }
    private let state = NIOLockedValueBox(State())

    func states(for guest: GuestWorkload) -> AsyncStream<GuestCredentialState> {
        let (stream, continuation) = AsyncStream<GuestCredentialState>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        state.withLockedValue { state in
            continuation.yield(state.current[guest] ?? .withheld(.disabled))
            state.subscribers[guest, default: []].append(continuation)
        }
        return stream
    }

    func publish(_ new: GuestCredentialState, for guest: GuestWorkload) {
        state.withLockedValue { state in
            state.current[guest] = new
            for subscriber in state.subscribers[guest] ?? [] { subscriber.yield(new) }
        }
    }

    func finish(_ guest: GuestWorkload) {
        state.withLockedValue { state in
            for subscriber in state.subscribers.removeValue(forKey: guest) ?? [] { subscriber.finish() }
        }
    }
}
