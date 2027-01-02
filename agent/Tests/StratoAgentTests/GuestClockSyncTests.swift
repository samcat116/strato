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
            return Date()
        }
        #expect(outcome == .set)
        #expect(calls == 4)
    }

    @Test("A guest without an agent costs a few seconds and gives a reason")
    func noAgent() async {
        let clock = ManualClock()
        let outcome = await GuestClockSync.run(on: clock) {
            throw libvirtError(.agentUnresponsive)
        }
        #expect(outcome == .notSet("from the daemon"))
        #expect(clock.now.offset <= GuestClockSync.window + GuestClockSync.pause)
    }

    @Test("A slow answer is set again, because the time was old by then")
    func slowAnswer() async {
        var calls = 0
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            calls += 1
            return Date(timeIntervalSinceNow: calls == 1 ? -4 : 0)
        }
        #expect(outcome == .set)
        #expect(calls == 2)
    }

    @Test("An agent that only ever answers late hasn't set the clock")
    func alwaysSlow() async {
        let outcome = await GuestClockSync.run(on: ManualClock()) { Date(timeIntervalSinceNow: -4) }
        #expect(outcome == .notSet("the guest agent answered too late"))
    }

    @Test("A guest that stopped isn't asked again")
    func otherFailure() async {
        var calls = 0
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            calls += 1
            throw libvirtError(.operationInvalid)
        }
        #expect(outcome == .notSet("from the daemon"))
        #expect(calls == 1)
    }

    @Test(
        "An agent without hwclock that refuses runs date, and one that set the clock anyway doesn't",
        arguments: [(TimeInterval(0), false), (-34, true)])
    func noHardwareClock(offset: TimeInterval, runsCommand: Bool) async throws {
        var commands: [[String]] = []
        _ = try await GuestClockSync.setThroughQEMUAgent {
            throw libvirtError(.agentCommandFailed)
        } guestTime: {
            Date(timeIntervalSinceNow: offset)
        } runCommand: {
            commands.append($0)
        }
        #expect(commands.count == (runsCommand ? 1 : 0))
        if let time = commands.first?.last {
            #expect(abs(try #require(TimeInterval(time.dropFirst())) - Date().timeIntervalSince1970) < 5)
        }
    }

    @Test("A guest that refuses both says why")
    func refusesBoth() async {
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            try await GuestClockSync.setThroughQEMUAgent {
                throw libvirtError(.agentCommandFailed)
            } guestTime: {
                .distantPast
            } runCommand: { _ in
                throw GuestCommand.Failure.exit(command: "date", code: 1)
            }
        }
        #expect(outcome == .notSet("from the daemon; 'date' ended with exit code 1"))
    }

    @Test("An agent that is gone for a moment after it refused is asked again")
    func goneAfterRefusal() async {
        var commands = 0
        let outcome = await GuestClockSync.run(on: ManualClock()) {
            try await GuestClockSync.setThroughQEMUAgent {
                throw libvirtError(.agentCommandFailed)
            } guestTime: {
                .distantPast
            } runCommand: { _ in
                commands += 1
                if commands == 1 { throw libvirtError(.agentUnresponsive) }
            }
        }
        #expect(outcome == .set)
        #expect(commands == 2)
    }

    @Test("The command gives the time in UTC, whatever the guest's settings")
    func command() {
        #expect(
            GuestClockSync.command(for: Date(timeIntervalSince1970: 1_700_000_000.25))
                == ["date", "-u", "-s", "@1700000000.250"])
    }
}
