import Testing

@testable import StratoAgentCore

@Suite("Stopping guests that live in the agent process")
@MainActor
struct GuestShutdownTests {
    /// Records what happens to every guest, in order.
    final class Log { var events: [String] = [] }

    final class Guest: StoppableGuest {
        let name: String
        let log: Log
        /// Whether the guest shuts down when asked.
        var obeys = true
        var isStopped = false
        var isPaused = false
        /// How many more looks find the guest in transition.
        var transitioning = 0
        var stopFails = false

        init(_ name: String, _ log: Log) { (self.name, self.log) = (name, log) }

        private var isSettled: Bool {
            guard transitioning == 0 else {
                transitioning -= 1
                return false
            }
            return true
        }
        var canRequestStop: Bool { !isPaused && !isStopped && isSettled }
        var canStop: Bool { !isStopped && isSettled }
        func resume() async throws {
            log.events.append("\(name) resumed")
            isPaused = false
        }
        func requestStop() throws {
            log.events.append("\(name) asked")
            if obeys { isStopped = true }
        }
        func stop() async throws {
            log.events.append("\(name) forced")
            struct Refused: Error {}
            if stopFails { throw Refused() }
            isStopped = true
        }
    }

    private func stopAll(
        _ guests: [Guest], gracePeriod: Duration = .milliseconds(300)
    ) async -> [String: any Error] {
        await GuestShutdown.stopAll(
            Dictionary(uniqueKeysWithValues: guests.map { ($0.name, $0 as any StoppableGuest) }),
            gracePeriod: gracePeriod, forceLimit: .milliseconds(100), pollInterval: .milliseconds(10))
    }

    @Test("Guests that obey are never forced, and the grace period isn't waited out")
    func obedientGuests() async {
        let log = Log()
        let start = ContinuousClock.now
        let failures = await stopAll([Guest("a", log), Guest("b", log)], gracePeriod: .seconds(60))
        #expect(failures.isEmpty)
        #expect(log.events.sorted() == ["a asked", "b asked"])
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test("Every guest is asked before any is forced, and they share one grace period")
    func stubbornGuests() async {
        let log = Log()
        let guests = ["a", "b", "c"].map { Guest($0, log) }
        guests.forEach { $0.obeys = false }
        #expect(await stopAll(guests).isEmpty)
        #expect(log.events.prefix(3).sorted() == ["a asked", "b asked", "c asked"])
        #expect(log.events.dropFirst(3).sorted() == ["a forced", "b forced", "c forced"])
    }

    @Test("A paused guest is resumed, so that it can act on the request")
    func pausedGuest() async {
        let log = Log()
        let guest = Guest("a", log)
        guest.isPaused = true
        #expect(await stopAll([guest]).isEmpty)
        #expect(log.events == ["a resumed", "a asked"])
    }

    @Test("A guest in transition is asked as soon as it settles")
    func transitioningGuest() async {
        let log = Log()
        let guest = Guest("a", log)
        guest.transitioning = 3
        #expect(await stopAll([guest], gracePeriod: .seconds(60)).isEmpty)
        #expect(log.events == ["a asked"])
    }

    @Test("Guests that can't be stopped are reported, and don't hold up the others")
    func failures() async {
        let log = Log()
        let (stuck, refusing, fine) = (Guest("stuck", log), Guest("refusing", log), Guest("fine", log))
        stuck.transitioning = .max
        refusing.obeys = false
        refusing.stopFails = true
        let failures = await stopAll([stuck, refusing, fine])
        #expect(Set(failures.keys) == ["stuck", "refusing"])
        #expect(failures["stuck"] as? GuestShutdown.Failure == .neverStoppable)
        #expect(fine.isStopped)
    }

    @Test("A stopped guest is left alone")
    func stoppedGuest() async {
        let log = Log()
        let guest = Guest("a", log)
        guest.isStopped = true
        #expect(await stopAll([guest]).isEmpty)
        #expect(log.events.isEmpty)
    }
}
