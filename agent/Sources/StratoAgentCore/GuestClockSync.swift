import Foundation
import Libvirt

/// Sets the clock of a guest that was just restored from a checkpoint (#2334).
///
/// The guest's clock goes on from the time at which the checkpoint was taken. Only
/// something in the guest can correct it: its guest agent, which this asks, or its
/// own time synchronization.
public enum GuestClockSync {
    public enum Outcome: Equatable, Sendable {
        case set
        /// Nobody set the clock, and why.
        case notSet(String)
    }

    /// How long a guest agent may take to answer after a restore. One that ran at
    /// the checkpoint goes on at once. A guest without one costs all of it, so it
    /// stays short.
    static let window: Duration = .seconds(10)
    static let pause: Duration = .milliseconds(500)
    /// The time is read before the call, so one that took longer left the clock
    /// behind by as much.
    static let maxDelay: Duration = .seconds(1)

    /// `setClock` sets the guest's clock to the host's current time, and
    /// `guestTime` reads it.
    public static func run(
        on clock: some Clock<Duration> = ContinuousClock(), setClock: () async throws -> Void,
        guestTime: () async throws -> Date
    ) async -> Outcome {
        let start = clock.now
        while true {
            let attempt = clock.now
            var outcome = Outcome.set
            do {
                try await setClock()
                if attempt.duration(to: clock.now) <= maxDelay { return .set }
            } catch {
                // QEMU's guest agent sets the clock first and then fails if the guest
                // has no `hwclock`, which Ubuntu and Debian no longer install.
                if isCommandFailure(error), let time = try? await guestTime(), abs(time.timeIntervalSinceNow) <= 2 {
                    return .set
                }
                outcome = .notSet(error.localizedDescription)
                guard isWorthRetrying(error) else { return outcome }
            }
            guard start.duration(to: clock.now) < window, (try? await clock.sleep(for: pause)) != nil else {
                return outcome
            }
        }
    }

    private static func isWorthRetrying(_ error: any Error) -> Bool {
        if case .timeout = error as? HypervisorServiceError { return true }
        return LibvirtFailure.isGuestAgentUnavailable(error) && !isCommandFailure(error)
    }

    /// Whether the agent answered, and refused or failed.
    private static func isCommandFailure(_ error: any Error) -> Bool {
        (error as? LibvirtError)?.code == .agentCommandFailed
    }
}
