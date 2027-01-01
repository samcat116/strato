import Fluent
import NIOConcurrencyHelpers
import Vapor

/// A report owns a session across many independent commits. Each transaction
/// collects its own hints and forwards them only on success. The report drains
/// them after unlocking, even if a later resource fails. Losing the process
/// loses only a wakeup: unconditional desired-state polls read committed rows.
final class DeferredDoorbells: Sendable {
    @TaskLocal static var current: DeferredDoorbells?

    struct Pending: Sendable {
        var agents: Set<String> = []
        var scopes: [DesiredStateScope] = []
    }

    private let pending = NIOLockedValueBox(Pending())

    func add(agentID: String) {
        pending.withLockedValue { _ = $0.agents.insert(agentID) }
    }

    func add(scope: DesiredStateScope) {
        pending.withLockedValue { $0.scopes.append(scope) }
    }

    func take() -> Pending {
        pending.withLockedValue { value in
            defer { value = Pending() }
            return value
        }
    }

    func deliver(on app: Application) async {
        let batch = take()
        if let parent = Self.current {
            parent.pending.withLockedValue {
                $0.agents.formUnion(batch.agents)
                $0.scopes.append(contentsOf: batch.scopes)
            }
            return
        }
        for scope in batch.scopes { await app.agentService.syncDesiredState(of: scope) }
        for agentID in batch.agents.sorted() { await app.agentService.syncDesiredState(agentId: agentID) }
    }
}

extension Database {
    /// Bind inside Fluent's callback, which can run in a different task.
    /// A failed commit discards the batch without waking readers.
    func finalizingTransaction<Value: Sendable>(
        app: Application, _ operation: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        let doorbells = DeferredDoorbells()
        let result = try await measuredTransaction { tx in
            try await DeferredDoorbells.$current.withValue(doorbells) { try await operation(tx) }
        }
        await doorbells.deliver(on: app)
        return result
    }
}
