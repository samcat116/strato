import Fluent
import NIOCore
import Testing

@testable import App

struct DatabaseRequireSQLTests {
    @Test("Missing SQL support cannot look like an empty lookup or a successful sweep")
    func missingSQLSupportThrows() async {
        let db = FluentOnlyDatabase()
        await #expect(throws: PostgreSQLRequired.self) {
            try await IAMNodeNames.names(of: [.platform], on: db)
        }
        await #expect(throws: PostgreSQLRequired.self) {
            try await IdempotencyService.sweepExpired(on: db)
        }
    }
}

/// None of these methods should be reached before checking for SQL support.
private struct FluentOnlyDatabase: Database {
    var context: DatabaseContext { fatalError() }
    var inTransaction: Bool { false }

    func execute(
        query: DatabaseQuery, onOutput: @escaping @Sendable (any DatabaseOutput) -> Void
    ) -> EventLoopFuture<Void> { fatalError() }
    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> { fatalError() }
    func execute(enum: DatabaseEnum) -> EventLoopFuture<Void> { fatalError() }
    func transaction<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        fatalError()
    }
    func withConnection<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        fatalError()
    }
}
