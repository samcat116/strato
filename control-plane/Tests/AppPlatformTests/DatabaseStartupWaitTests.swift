import AppTestSupport
import FluentPostgresDriver
import Foundation
import Logging
import SQLKit
import Testing
import Vapor

@testable import App

@Suite("Database startup wait", .postgresFixture)
struct DatabaseStartupWaitTests {
    private struct Refused: Error {}

    private let logger = Logger(label: "test.database-startup-wait")

    @Test("Keeps trying until the database answers")
    func retriesUntilReachable() async throws {
        var attempts = 0
        try await DatabaseStartupWait.run(timeout: .seconds(30), pollInterval: .milliseconds(1), logger: logger) {
            attempts += 1
            if attempts < 4 { throw Refused() }
        }
        #expect(attempts == 4)
    }

    @Test("Gives up with the last error once the timeout has passed")
    func givesUpAfterTimeout() async throws {
        var attempts = 0
        await #expect(throws: Refused.self) {
            try await DatabaseStartupWait.run(
                timeout: .milliseconds(20), pollInterval: .milliseconds(5), logger: logger
            ) {
                attempts += 1
                throw Refused()
            }
        }
        #expect(attempts > 1)
    }

    @Test("Cancellation ends the wait")
    func stopsWhenCancelled() async throws {
        let logger = self.logger
        let wait = Task {
            try await DatabaseStartupWait.run(timeout: .seconds(300), pollInterval: .seconds(60), logger: logger) {
                throw Refused()
            }
        }
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test("A server that is starting or full is waited for", arguments: ["57P03", "57P01", "53300"])
    func transientServerErrors(sqlState: String) async throws {
        let error = try await serverError(sqlState: sqlState)
        #expect(DatabaseStartupWait.isWorthRetrying(error))
    }

    @Test("A wrong password or missing database fails at once", arguments: ["28P01", "28000", "3D000"])
    func permanentServerErrors(sqlState: String) async throws {
        let error = try await serverError(sqlState: sqlState)
        var attempts = 0
        await #expect(throws: PSQLError.self) {
            try await DatabaseStartupWait.run(
                timeout: .seconds(300), pollInterval: .seconds(60), logger: logger
            ) {
                attempts += 1
                throw error
            }
        }
        #expect(attempts == 1)
    }

    /// The driver's own error for a given SQLSTATE, raised by a real server.
    private func serverError(sqlState: String) async throws -> any Error {
        let app = try await Application.makeForBareDatabaseTesting()
        var raised: (any Error)?
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DO $$ BEGIN RAISE EXCEPTION 'test' USING ERRCODE = '\(unsafeRaw: sqlState)'; END $$")
                .run()
        } catch {
            raised = error
        }
        try await app.shutdownForTesting()
        return try #require(raised)
    }
}
