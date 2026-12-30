import Foundation

/// Lets one `strato` process at a time refresh a login.
///
/// `CredentialSession` already makes the calls of one process share a refresh.
/// Scripts start many processes, though, and two of them sending the same
/// refresh token looks like a stolen one to the server, which then revokes the
/// login. The system drops the lock when a process ends, so none is left behind.
enum RefreshLock {
    static func withLock<T: Sendable>(
        in directory: URL, patience: Duration = .seconds(120),
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        let descriptor = open(
            directory.appendingPathComponent("credentials.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        // A file system without locks, or a read-only one, is no reason to stop
        // a refresh that worked before.
        guard descriptor >= 0 else { return try await body() }
        defer { close(descriptor) }

        let giveUp = ContinuousClock.now + patience
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { break }
            guard ContinuousClock.now < giveUp else {
                throw CLIError.timedOut("Another strato command is still refreshing this login. Try again.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await body()
    }
}
