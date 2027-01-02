import Foundation
import Libvirt

/// Sets the clock of a guest that was just restored from a checkpoint (#2334).
///
/// The guest's clock goes on from the time at which the checkpoint was taken. Only
/// something in the guest can correct it: one of its guest agents, which this asks,
/// or its own time synchronization.
public enum GuestClockSync {
    public enum Outcome: Equatable, Sendable {
        case set
        /// Nobody set the clock, and why.
        case notSet(String)
    }

    /// How long a guest agent may take to answer after a restore. One that ran at
    /// the checkpoint goes on at once. A guest without one costs all of it, so it
    /// stays short.
    public static let window: Duration = .seconds(10)
    /// The same for the Strato guest agent, after which QEMU's gets its turn.
    public static let stratoAgentWindow: Duration = .seconds(3)
    static let pause: Duration = .milliseconds(500)
    /// The time is read before the call, so one that took longer left the clock
    /// behind by as much.
    static let maxDelay: TimeInterval = 1

    /// Sets the clock to `time`, for agents that can only run a command.
    public static func command(for time: Date) -> [String] {
        ["date", "-u", "-s", String(format: "@%.3f", time.timeIntervalSince1970)]
    }

    /// `setClock` sets the guest's clock to the host's current time, and returns
    /// that time.
    public static func run(
        on clock: some Clock<Duration> = ContinuousClock(), window: Duration = window,
        setClock: () async throws -> Date
    ) async -> Outcome {
        let start = clock.now
        while true {
            let outcome: Outcome
            do {
                guard -(try await setClock()).timeIntervalSinceNow > maxDelay else { return .set }
                outcome = .notSet("the guest agent answered too late")
            } catch {
                outcome = .notSet(reason(error))
                guard isWorthRetrying(error) else { return outcome }
            }
            guard start.duration(to: clock.now) < window, (try? await clock.sleep(for: pause)) != nil else {
                return outcome
            }
        }
    }

    /// Sets the clock through QEMU's guest agent. It needs `hwclock` for that, which
    /// Ubuntu and Debian no longer install. Without it, some releases set the clock
    /// and then fail, and others refuse at once. `guestTime` tells them apart, and
    /// `runCommand` runs a command in the guest in place of a refused call.
    public static func setThroughQEMUAgent(
        setClock: () async throws -> Date, guestTime: () async throws -> Date,
        runCommand: ([String]) async throws -> Void
    ) async throws -> Date {
        do {
            return try await setClock()
        } catch let refusal where isCommandFailure(refusal) {
            if let time = try? await guestTime(), abs(time.timeIntervalSinceNow) <= 2 { return Date() }
            let now = Date()
            do {
                try await runCommand(command(for: now))
            } catch {
                throw Refused(refusal: refusal, error: error)
            }
            return now
        }
    }

    /// The agent refused to set the clock, and the command failed with `error`.
    private struct Refused: LocalizedError {
        let refusal: any Error
        let error: any Error
        var errorDescription: String? { "\(reason(refusal)); \(reason(error))" }
    }

    private static func isWorthRetrying(_ error: any Error) -> Bool {
        if let refused = error as? Refused { return isWorthRetrying(refused.error) }
        if case .timeout = error as? HypervisorServiceError { return true }
        if case .guestAgentNotResponding = error as? VMExecBridgeError { return true }
        return LibvirtFailure.isGuestAgentUnavailable(error) && !isCommandFailure(error)
    }

    /// Whether the agent answered, and refused or failed.
    private static func isCommandFailure(_ error: any Error) -> Bool {
        (error as? LibvirtError)?.code == .agentCommandFailed
    }

    /// libvirt's errors have their text only in `message`.
    private static func reason(_ error: any Error) -> String {
        if let error = error as? LibvirtError, !error.message.isEmpty { return error.message }
        return error.localizedDescription
    }
}
