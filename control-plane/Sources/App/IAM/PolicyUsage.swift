import Fluent
import Foundation
import NIOConcurrencyHelpers
import SQLKit
import Tracing
import Vapor

/// Keeps the last day on which each policy, and each permission of it, allowed or
/// blocked something (#2039).
///
/// The decision log can't answer that: its rows are swept, and dropped under
/// load. Here one day is all there is to know, so each server writes a policy and
/// an action once a day and answers every later use from memory. If that write
/// fails, the next use tries again.
///
/// Every policy that allowed a request counts, because each would have been
/// enough. A question that only decides what a page shows doesn't count, or every
/// button would keep its permission in use. See `asking`.
final class PolicyUsage: Sendable {
    struct Use: Hashable, Sendable {
        /// As a decision names it: `policy-<id>`.
        let policy: String
        let action: String
    }

    private struct State {
        /// Days since 1970 in UTC.
        var day = 0
        /// What this server has seen today.
        var seen: Set<Use> = []
        var waiting: [Use: Int] = [:]
        var isWriting = false
        /// Batches on their way to the database.
        var inFlight = 0
    }

    /// Past this many, a server starts over and writes some of them again.
    private static let maximumSeen = 200_000
    private static let maximumRows = 5_000

    @TaskLocal private static var isUse = true

    private let app: Application
    private let isOn: Bool
    private let state = NIOLockedValueBox(State())

    init(app: Application, isOn: Bool) {
        self.app = app
        self.isOn = isOn
    }

    /// Runs checks whose answers are only shown, such as whether to offer a button.
    static func asking<Result>(_ body: () async throws -> Result) async rethrows -> Result {
        try await $isUse.withValue(false, operation: body)
    }

    // MARK: - Noting

    /// - Parameter policies: the IDs behind a decision, as enforcement got it, also
    ///   when it came from the request's memo: an earlier question about the same
    ///   may not have counted.
    func note(_ policies: [String], action: String, at now: Date = Date()) {
        guard isOn, Self.isUse else { return }
        let day = Int(now.timeIntervalSince1970 / 86400)
        let mustStart = state.withLockedValue { state -> Bool in
            if state.day != day || state.seen.count > Self.maximumSeen {
                state.day = day
                state.seen.removeAll(keepingCapacity: true)
            }
            for id in policies where id.hasPrefix(PolicyDescriptor.policyIDPrefix) {
                let use = Use(policy: id, action: action)
                if state.seen.insert(use).inserted { state.waiting[use] = day }
            }
            guard !state.waiting.isEmpty, !state.isWriting else { return false }
            state.isWriting = true
            return true
        }
        guard mustStart else { return }
        app.backgroundTasks.spawn { [self] in
            await ServiceContext.$current.withValue(nil) {
                // Right after midnight many come at once.
                try? await Task.sleep(for: .seconds(1))
                while await writeWaiting(retiring: true) {}
            }
        }
    }

    // MARK: - Writing

    /// Writes what is waiting now, before the database goes away.
    func flush() async {
        while await writeWaiting(retiring: false) {}
        while state.withLockedValue({ $0.inFlight > 0 }), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// - Parameter retiring: whether the one writer stops when nothing is left.
    /// - Returns: whether to go on.
    private func writeWaiting(retiring: Bool) async -> Bool {
        let batch = state.withLockedValue { state in
            let batch = Array(state.waiting.prefix(Self.maximumRows))
            for (use, _) in batch { state.waiting[use] = nil }
            if batch.isEmpty {
                if retiring { state.isWriting = false }
            } else {
                state.inFlight += 1
            }
            return batch
        }
        guard !batch.isEmpty else { return false }
        defer { state.withLockedValue { $0.inFlight -= 1 } }
        do {
            guard let db = app.liveDB else { throw Abort(.serviceUnavailable) }
            let sql = try db.requireSQL()
            try await Self.write(batch, on: sql)
            return true
        } catch {
            app.logger.warning(
                "Failed to write when policies were last used; the next use tries again",
                metadata: ["count": .stringConvertible(batch.count), "error": .string(String(reflecting: error))])
            state.withLockedValue { state in
                for (use, _) in batch { state.seen.remove(use) }
                if retiring { state.isWriting = false }
            }
            return false
        }
    }

    private static func write(_ batch: [(key: Use, value: Int)], on sql: any SQLDatabase) async throws {
        let rows = batch.compactMap { use, day -> (id: UUID, action: String, day: Int)? in
            UUID(uuidString: String(use.policy.dropFirst(PolicyDescriptor.policyIDPrefix.count)))
                .map { ($0, use.action, day) }
        }
        // The join leaves out custom Cedar policies, whose IDs look the same, and
        // policies that are gone. In one order, so that two servers don't block
        // each other.
        try await sql.raw(
            """
            INSERT INTO policy_usage (policy_id, action, last_day)
            SELECT p.id, u.action, DATE '1970-01-01' + u.day::int
            FROM unnest(\(bind: rows.map(\.id)), \(bind: rows.map(\.action)), \(bind: rows.map(\.day)))
                AS u (policy_id, action, day)
            JOIN policies p ON p.id = u.policy_id
            ORDER BY p.id, u.action
            ON CONFLICT (policy_id, action) DO UPDATE SET last_day = EXCLUDED.last_day
            WHERE policy_usage.last_day < EXCLUDED.last_day
            """
        ).run()
    }

    // MARK: - Reading

    /// The last day each of these was used, as `2026-12-29`. None for one that
    /// never was since recording began.
    static func lastDays(of policies: [UUID], on sql: any SQLDatabase) async throws -> [UUID: String] {
        guard !policies.isEmpty else { return [:] }
        struct Row: Decodable {
            let id: UUID
            let day: String
        }
        let rows = try await sql.raw(
            """
            SELECT policy_id AS id, to_char(max(last_day), 'YYYY-MM-DD') AS day FROM policy_usage
            WHERE policy_id = ANY(\(bind: policies)) GROUP BY policy_id
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.day) })
    }

    /// The last day each action was used through this policy.
    static func lastDays(ofActionsIn policy: UUID, on sql: any SQLDatabase) async throws -> [String: String] {
        struct Row: Decodable {
            let action: String
            let day: String
        }
        let rows = try await sql.raw(
            """
            SELECT action, to_char(last_day, 'YYYY-MM-DD') AS day FROM policy_usage WHERE policy_id = \(bind: policy)
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.action, $0.day) })
    }

    /// How many days something goes without use before Strato calls it unused.
    static let daysUntilUnused = 90

    /// The same day a number of days ago, in the form that `lastDays` gives.
    static func day(_ days: Int, before now: Date = Date()) -> String {
        String(now.addingTimeInterval(-86400 * Double(days)).formatted(.iso8601).prefix(10))
    }

    /// What is left of a policy's permissions without the actions that nobody used.
    /// An entry that was used in full stays as it is written.
    static func reduce(_ permissions: [String], toUsed used: Set<String>) -> [String] {
        var kept: [PolicyPermission] = []
        var single: Set<String> = []
        for entry in permissions.map(PolicyPermission.init) {
            let isUsed =
                if case .action(let action) = entry { used.contains(action) } else { entry.actions.isSubset(of: used) }
            if isUsed, !entry.actions.isEmpty {
                kept.append(entry)
            } else {
                single.formUnion(entry.actions.intersection(used))
            }
        }
        // `org:update` includes `org:manageMembers`, which then says nothing more.
        let rest = single.filter { action in
            !kept.covers(action) && !single.contains { $0 != action && PolicyPermission.action($0).covers(action) }
        }
        return kept.map(\.text) + rest.sorted()
    }
}

extension Application {
    private struct PolicyUsageKey: StorageKey, LockKey {
        typealias Value = PolicyUsage
    }

    private struct RecordsPolicyUsageKey: StorageKey {
        typealias Value = Bool
    }

    /// Off in tests that don't ask for it, like the decision log. Set it before
    /// the first check.
    var recordsPolicyUsage: Bool {
        get { storage[RecordsPolicyUsageKey.self] ?? (environment != .testing) }
        set { setStorageValue(RecordsPolicyUsageKey.self, to: newValue) }
    }

    var policyUsage: PolicyUsage {
        lazyService(PolicyUsageKey.self) { PolicyUsage(app: self, isOn: recordsPolicyUsage) }
    }
}
