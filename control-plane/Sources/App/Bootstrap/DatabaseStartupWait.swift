import FluentPostgresDriver
import Logging
import SQLKit
import Vapor

/// Waits for PostgreSQL to accept connections before the first migration query.
///
/// After a host reboot, Docker starts every container at once and ignores
/// `depends_on`, so the control plane regularly beats Postgres by a second or
/// two. Exiting then works only if whatever restarts the process also tolerates
/// the exit, and it buries a normal boot under a crash report.
///
/// Only failures that waiting can fix are retried. A wrong password or a missing
/// database still stops startup at once, with its own error.
enum DatabaseStartupWait {
    /// SQLSTATEs with which a server that is up turns a client away for now:
    /// starting up or recovering, shutting down, and out of connection slots.
    private static let transientServerStates: Set<String> = ["57P01", "57P02", "57P03", "53300"]

    static func isWorthRetrying(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        guard let sqlState = DatabaseTransactionFailure.sqlState(error) else {
            // No answer from a server: refused, unresolvable, timed out, or cut off.
            return true
        }
        return transientServerStates.contains(sqlState)
    }

    /// Runs `probe` until it succeeds. Rethrows its last error once `timeout`
    /// has passed, or at once if waiting cannot help.
    static func run(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(500),
        logger: Logger,
        probe: () async throws -> Void
    ) async throws {
        let start = ContinuousClock.now
        var attempts = 0
        while true {
            attempts += 1
            do {
                try await probe()
                if attempts > 1 {
                    logger.notice(
                        "PostgreSQL is reachable",
                        metadata: ["waited": .stringConvertible(ContinuousClock.now - start)])
                }
                return
            } catch {
                guard isWorthRetrying(error) else { throw error }
                guard ContinuousClock.now - start < timeout else {
                    logger.critical(
                        "PostgreSQL is still unreachable; giving up",
                        metadata: ["timeout": .stringConvertible(timeout)])
                    throw error
                }
                if attempts == 1 {
                    logger.notice(
                        "Waiting for PostgreSQL",
                        metadata: [
                            "timeout": .stringConvertible(timeout),
                            "error": .string(String(reflecting: error)),
                        ])
                }
            }
            try await Task.sleep(for: pollInterval)
        }
    }
}

extension Application {
    func waitForDatabase() async throws {
        try await DatabaseStartupWait.run(
            timeout: .seconds(controlPlaneConfiguration.double(.databaseStartupTimeoutSeconds)),
            logger: logger
        ) {
            guard let sql = db as? any SQLDatabase else { return }
            try await sql.raw("SELECT 1").run()
        }
    }
}
