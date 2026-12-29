import AppTestSupport
import Foundation
import Logging
import PostgresNIO
import Testing
import Vapor
import VaporTesting

@testable import App

/// Fires one operation twice at the same instant, on two control plane replicas
/// that share a database, and compares what is left behind with what the same
/// two calls leave behind when they run one after the other.
///
/// Two requests that merely start together often miss a race by a few
/// microseconds. So the harness first opens a transaction that takes every
/// table in EXCLUSIVE mode: plain reads pass, while row locks and writes wait.
/// Both calls read, reach their first lock or write, and queue. When PostgreSQL
/// shows both of them waiting, the transaction commits and they go on together.
/// A handler that checks first and writes later therefore always loses here.
enum DoubleFire {
    /// What each case did, for a person to read. Off unless asked for.
    static func report(_ line: @autoclosure () -> String) {
        if Environment.get("DOUBLE_FIRE_REPORT") != nil { print(line()) }
    }

    /// How the pair is fired.
    enum Shape: String, Sendable {
        case sequential
        case simultaneous
    }

    /// Where the two calls land.
    enum Placement: Sendable {
        /// On two replicas that share Valkey.
        case replicas
        /// On two replicas that can't reach Valkey, so no sweep lock holds.
        case replicasWithoutValkey
        /// On one replica, like two messages of one connection.
        case oneReplica
    }

    struct Outcome: Sendable {
        var responses: [Reply] = []
        /// Rows of every table before the first call.
        var rowsBefore: [String: [String]] = [:]
        /// Requests to the outside world, and how many the first call made.
        var sent: [String] = []
        var sentByFirst = 0
        /// Rows of every table after both calls.
        var rows: [String: [String]] = [:]
        /// Rows of every table after the first of two calls in a row.
        var rowsAfterFirst: [String: [String]] = [:]
        /// Whether both calls were seen waiting before they were let through.
        var met = false
        /// How far apart the two calls left the barrier.
        var skew: Duration = .zero

        var statuses: [UInt] { responses.map(\.status).sorted() }
    }

    struct Reply: Sendable {
        let status: UInt
        let body: String
    }

    typealias Call = @Sendable (Application) async throws -> Reply

    /// Runs `call`, and then `other` or `call` again, in the given shape, on a
    /// fresh clone of the seeded database.
    static func run(
        _ shape: Shape, world: DoubleFireWorld, before: [String] = [], placement: Placement = .replicas,
        prepare: @Sendable (Application) async throws -> Void = { _ in },
        _ call: @escaping Call, and other: Call? = nil
    ) async throws -> Outcome {
        let database = try await PostgresTestDatabases.shared.cloneDatabaseForTest(world.database)
        let control = try await connect(to: database)
        do {
            // One statement at a time, since PostgreSQL prepares each of them.
            for statement in before.flatMap({ $0.split(separator: ";") }) {
                try await execute(String(statement), on: control)
            }
            let outcome = try await fire(
                shape, database: database, control: control, placement: placement, prepare: prepare,
                [call, other ?? call])
            try await control.close()
            return outcome
        } catch {
            try? await control.close()
            throw error
        }
    }

    private static func fire(
        _ shape: Shape, database: String, control: PostgresConnection, placement: Placement,
        prepare: @Sendable (Application) async throws -> Void, _ calls: [Call]
    ) async throws -> Outcome {
        // What both replicas reach over the network: Valkey, SPIRE, storage.
        let outside = DoubleFireOutside()
        var replicas: [Application] = []
        for _ in 0..<(shape == .simultaneous && placement != .oneReplica ? 2 : 1) {
            let replica = try await Application.makeForTesting(database: database, owningDatabase: false)
            replica.acceptsOlderRules = true
            replicas.append(replica)
            try await outside.connect(replica, reachingValkey: placement != .replicasWithoutValkey)
            try await prepare(replica)
        }

        var outcome = Outcome()
        outside.sent.withLockedValue { $0.removeAll() }
        outcome.rowsBefore = try await snapshot(control)
        switch shape {
        case .sequential:
            outcome.responses = [try await calls[0](replicas[0])]
            // Whatever the first call left running in the background is part of it.
            await replicas[0].backgroundTasks.drain()
            outcome.rowsAfterFirst = try await snapshot(control)
            outcome.sentByFirst = outside.sent.withLockedValue { $0.count }
            guard (200..<300).contains(outcome.responses[0].status) else { break }
            // Without Valkey, the first pass left no sweep lock behind.
            if placement == .replicasWithoutValkey {
                replicas[0].coordination = CoordinationService(
                    store: InMemoryCoordinationStore(), logger: replicas[0].logger)
            }
            outcome.responses.append(try await calls[1](replicas[0]))
        case .simultaneous:
            try await fireTogether(
                placement == .oneReplica ? [replicas[0], replicas[0]] : replicas, control: control, calls,
                into: &outcome)
        }
        for replica in replicas { try await replica.asyncShutdown() }
        outcome.rows = try await snapshot(control)
        outcome.sent = outside.sent.withLockedValue { $0.sorted() }
        return outcome
    }

    private static func fireTogether(
        _ replicas: [Application], control: PostgresConnection, _ operations: [Call], into outcome: inout Outcome
    ) async throws {
        let tables = try await tableNames(control)
        try await execute("BEGIN", on: control)
        try await execute(
            "LOCK TABLE \(tables.map { "\"\($0)\"" }.joined(separator: ", ")) IN EXCLUSIVE MODE", on: control)

        let barrier = Barrier(parties: replicas.count)
        let finished = Counter()
        let calls = zip(replicas, operations).map { replica, call in
            Task {
                let left = await barrier.arrive()
                defer { finished.increment() }
                return (left, try await call(replica))
            }
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            let waiting = try await waitingCount(control)
            if waiting + finished.value >= replicas.count {
                outcome.met = waiting == replicas.count
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await execute("COMMIT", on: control)

        var departures: [ContinuousClock.Instant] = []
        for call in calls {
            let (left, reply) = try await call.value
            departures.append(left)
            outcome.responses.append(reply)
        }
        if let first = departures.min(), let last = departures.max() { outcome.skew = last - first }
    }

    // MARK: - Barrier

    /// Lets nobody through until everybody is there.
    private actor Barrier {
        private let parties: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(parties: Int) { self.parties = parties }

        func arrive() async -> ContinuousClock.Instant {
            if waiting.count + 1 < parties {
                await withCheckedContinuation { waiting.append($0) }
            } else {
                for waiter in waiting { waiter.resume() }
                waiting.removeAll()
            }
            return ContinuousClock.now
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    // MARK: - Database

    private static let logger: Logger = {
        var logger = Logger(label: "strato.test.double-fire")
        logger.logLevel = .error
        return logger
    }()

    static func connect(to database: String) async throws -> PostgresConnection {
        try await PostgresConnection.connect(
            on: PostgresTestDatabases.appEventLoopGroup.next(),
            configuration: .init(
                host: Environment.get("DATABASE_HOST") ?? "localhost",
                port: Environment.get("DATABASE_PORT").flatMap(Int.init(_:)) ?? 5432,
                username: Environment.get("DATABASE_USERNAME") ?? "strato",
                password: Environment.get("DATABASE_PASSWORD") ?? "strato_password",
                database: database, tls: .disable),
            id: 1, logger: logger)
    }

    static func execute(_ sql: String, on connection: PostgresConnection) async throws {
        for try await _ in try await connection.query(PostgresQuery(unsafeSQL: sql), logger: logger) {}
    }

    private static func tableNames(_ connection: PostgresConnection) async throws -> [String] {
        let rows = try await connection.query(
            """
            SELECT relname::text FROM pg_class
            WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace ORDER BY relname
            """, logger: logger)
        var names: [String] = []
        for try await name in rows.decode(String.self) { names.append(name) }
        return names
    }

    private static func waitingCount(_ connection: PostgresConnection) async throws -> Int {
        let rows = try await connection.query(
            """
            SELECT count(DISTINCT pid)::int FROM pg_locks
            WHERE NOT granted AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
            """, logger: logger)
        for try await count in rows.decode(Int.self) { return count }
        return 0
    }

    // MARK: - Comparing runs

    /// Tables that record requests or cache answers instead of holding state.
    private static let ignoredTables: Set<String> = [
        "_fluent_migrations", "_fluent_sessions", "audit_events", "idempotency_keys", "iam_decision_logs",
    ]

    private static func snapshot(_ connection: PostgresConnection) async throws -> [String: [String]] {
        let tables = try await tableNames(connection).filter { !ignoredTables.contains($0) }
        let union =
            tables.map { "SELECT '\($0)'::text, to_jsonb(t)::text FROM \"\($0)\" t" }
            .joined(separator: " UNION ALL ")
            // Of the records, only those that a job should have removed count.
            + ["audit_events", "iam_decision_logs", "idempotency_keys"].map {
                " UNION ALL SELECT 'old \($0)', count(*)::text FROM \($0) WHERE created_at < now() - interval '1 day'"
            }.joined()
        var result: [String: [String]] = [:]
        let rows = try await connection.query(PostgresQuery(unsafeSQL: union), logger: logger)
        for try await (table, row) in rows.decode((String, String).self) {
            result[table, default: []].append(row)
        }
        return result
    }
}
