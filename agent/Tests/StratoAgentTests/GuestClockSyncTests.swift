import Foundation
import Libvirt
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Clock of a restored guest")
struct GuestClockSyncTests {
    /// Moves on only when somebody sleeps, so that no test waits.
    private final class ManualClock: Clock {
        struct Instant: InstantProtocol {
            var offset: Duration = .zero
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
        }

        private let current = Mutex(Instant())
        var now: Instant { current.withLock { $0 } }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            current.withLock { $0 = max($0, deadline) }
        }
        func advance(by duration: Duration) { current.withLock { $0 = $0.advanced(by: duration) } }
    }

    private func libvirtError(_ code: LibvirtErrorCode) -> LibvirtError {
        LibvirtError(code: code, domain: 10, message: "from the daemon", level: .error)
    }

    @Test("An agent that needs a moment after the restore still sets the clock")
    func agentComesBack() async {
        let clock = ManualClock()
        var calls = 0
        let outcome = await GuestClockSync.run(on: clock) {
            calls += 1
            if calls < 4 { throw libvirtError(.agentUnresponsive) }
        } guestTime: {
            .distantPast
        }
        #expect(outcome == .set)
        #expect(calls == 4)
    }

    @Test("A guest without an agent costs a few seconds and gives a reason")
    func noAgent() async {
        let clock = ManualClock()
        let outcome = await GuestClockSync.run(on: clock) {
            throw libvirtError(.agentUnresponsive)
        } guestTime: {
            throw libvirtError(.agentUnresponsive)
        }
        guard case .notSet = outcome else {
            Issue.record("the clock can't have been set")
            return
        }
        #expect(clock.now.offset <= GuestClockSync.window + GuestClockSync.pause)
    }

    @Test("A slow answer is set again, because the time was old by then")
    func slowAnswer() async {
        let clock = ManualClock()
        var calls = 0
        let outcome = await GuestClockSync.run(on: clock) {
            calls += 1
            if calls == 1 { clock.advance(by: .seconds(4)) }
        } guestTime: {
            .distantPast
        }
        #expect(outcome == .set)
        #expect(calls == 2)
    }

    @Test("A guest that stopped isn't asked again")
    func otherFailure() async {
        var calls = 0
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            calls += 1
            throw libvirtError(.operationInvalid)
        } guestTime: {
            .now
        }
        #expect(outcome != .set)
        #expect(calls == 1)
    }

    @Test(
        "An agent that sets the clock and then fails for want of hwclock has set it",
        arguments: [(TimeInterval(0), true), (-34, false)])
    func noHardwareClock(offset: TimeInterval, isSet: Bool) async {
        var calls = 0
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            calls += 1
            throw libvirtError(.agentCommandFailed)
        } guestTime: {
            Date(timeIntervalSinceNow: offset)
        }
        #expect((outcome == .set) == isSet)
        #expect(calls == 1)
    }
}
