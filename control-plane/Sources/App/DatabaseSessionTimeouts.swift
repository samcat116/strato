import Fluent
import NIOCore
import SQLKit

/// Serving budgets are session settings, applied after authentication so they
/// work with PgBouncer. Migrations temporarily disable these two budgets on
/// their pinned connection; their separate statement deadline remains active.
struct DatabaseSessionTimeouts: Sendable, Equatable {
    static let defaults = Self(lockMilliseconds: 5_000, idleInTransactionMilliseconds: 60_000, validated: ())
    /// How long PostgreSQL keeps the session of a replica that lost its power or
    /// its network. Such a replica closes nothing, and its advisory locks last as
    /// long as its sessions: with Linux's defaults over two hours, in which an
    /// agent whose lock it held can't register anywhere. Shorter than the 30
    /// seconds that a registration waits for that lock.
    static let silenceLimitSeconds = 20
    let lockMilliseconds: Int
    let idleInTransactionMilliseconds: Int

    private init(lockMilliseconds: Int, idleInTransactionMilliseconds: Int, validated: Void) {
        self.lockMilliseconds = lockMilliseconds
        self.idleInTransactionMilliseconds = idleInTransactionMilliseconds
    }

    init(lockMilliseconds: Int, idleInTransactionMilliseconds: Int) throws {
        for (key, value) in [
            ("DATABASE_LOCK_TIMEOUT_MS", lockMilliseconds),
            ("DATABASE_IDLE_IN_TRANSACTION_TIMEOUT_MS", idleInTransactionMilliseconds),
        ] {
            guard (1...DatabaseStatementTimeout.maximumMilliseconds).contains(value) else {
                throw DatabaseStatementTimeoutConfigurationError.invalidValue(environmentKey: key, raw: String(value))
            }
        }
        self.init(
            lockMilliseconds: lockMilliseconds, idleInTransactionMilliseconds: idleInTransactionMilliseconds,
            validated: ())
    }

    func apply(on database: any Database, migration: Bool = false) -> EventLoopFuture<Void> {
        do {
            return try apply(on: database.requireSQL(), migration: migration)
        } catch {
            return database.eventLoop.makeFailedFuture(error)
        }
    }

    func apply(on database: any SQLDatabase, migration: Bool = false) -> EventLoopFuture<Void> {
        database.raw(
            """
            SELECT set_config('tcp_keepalives_idle', \(bind: String(Self.silenceLimitSeconds / 2)), false),
                   set_config('tcp_keepalives_interval', \(bind: String(Self.silenceLimitSeconds / 4)), false),
                   set_config('tcp_keepalives_count', '2', false),
                   set_config('tcp_user_timeout', \(bind: String(Self.silenceLimitSeconds * 1000)), false),
                   set_config('lock_timeout', \(bind: String(migration ? 0 : lockMilliseconds)), false),
                   set_config('idle_in_transaction_session_timeout', \(bind: String(migration ? 0 : idleInTransactionMilliseconds)), false)
            """
        ).run()
    }
}
