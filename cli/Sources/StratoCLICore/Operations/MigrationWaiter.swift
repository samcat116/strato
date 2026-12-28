import Foundation
import StratoAPIClient

/// The generated `VMMigration`, under the name the commands use.
public typealias VMMigration = Components.Schemas.VMMigration

extension VMMigration {
    public var isTerminal: Bool {
        switch status {
        case .running, .cancelling, .completing, .reverting: false
        case .succeeded, .failed, .cancelled: true
        }
    }
}

/// Polls a VM's move until it has ended (STR-13). A move is not an operation:
/// it changes where the VM runs, not what is asked of it, so it has a record
/// and an id of its own.
public struct MigrationWaiter: Sendable {
    public let pollInterval: Double
    public let timeout: Double
    private let sleeper: @Sendable (_ seconds: Double) async throws -> Void

    /// The timeout is generous because a large, busy guest legitimately takes
    /// long, and the control plane has a deadline of its own that ends a move.
    public init(
        pollInterval: Double = 2,
        timeout: Double = 3600,
        sleeper: @escaping @Sendable (_ seconds: Double) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.pollInterval = pollInterval
        self.timeout = timeout
        self.sleeper = sleeper
    }

    /// Returns the ended migration, throwing `CLIError.operationFailed` unless
    /// the VM is on its new host.
    @discardableResult
    public func wait(for accepted: VMMigration, client: any APIProtocol) async throws -> VMMigration {
        let deadline = try PollingDeadline(
            timeout: timeout,
            message: "Timed out after \(timeout)s waiting for migration \(accepted.id); "
                + "check it later with 'strato vm migrations \(accepted.vmId)'.")
        let current = try await deadline.run {
            var migration = accepted
            var delay = pollInterval
            while !migration.isTerminal {
                try await deadline.pause(delay, using: sleeper)
                do {
                    migration = try await client.getVMMigration(
                        path: .init(vmID: accepted.vmId, migrationID: accepted.id)
                    ).ok.body.json
                    delay = pollInterval
                } catch {
                    guard case .api(status: 429, message: _) = CLIError.from(error) else { throw error }
                    delay = max(pollInterval, OperationWaiter.rateLimitPause)
                }
            }
            return migration
        }
        guard current.status == .succeeded else {
            throw CLIError.operationFailed(
                kind: "migrate", message: current.error ?? "The move was \(current.status.rawValue).")
        }
        return current
    }
}
