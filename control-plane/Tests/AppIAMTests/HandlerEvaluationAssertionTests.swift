import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The default-deny middleware's backstop: a handler-checked route that serves
/// without asking the evaluator anything is a forgotten check, and fails under
/// `.testing`. Reads are held to it like mutations (STR-410).
@Suite("Handler Evaluation Assertion Tests", .serialized, .postgresFixture)
struct HandlerEvaluationAssertionTests {

    private func status(_ path: String, on app: Application, token: String) async throws -> HTTPStatus {
        var status = HTTPStatus.ok
        try await app.test(.GET, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { res in
            status = res.status
        }
        return status
    }

    @Test("A read that decides nothing fails, and one scoped to no rows passes")
    func readsMustDecide() async throws {
        try await withTestApp { app in
            // Under a handler-checked prefix, so the middleware classifies them.
            app.get("api", "quotas", "test-undecided") { _ in "rows nobody decided" }
            app.get("api", "quotas", "test-empty-scope") { req async throws -> String in
                _ = try await req.canFilter("project:read", on: [])
                return "no rows"
            }
            app.get("api", "quotas", "test-declared") { req -> String in
                req.markUndecidedRead()
                return "nothing to decide"
            }

            let user = try await TestDataBuilder(db: app.db).createUser(
                username: "assertion-reader", email: "assertion-reader@example.com")
            let token = try await user.generateAPIKey(on: app.db)

            #expect(
                try await status("/api/quotas/test-undecided", on: app, token: token) == .internalServerError)
            #expect(try await status("/api/quotas/test-empty-scope", on: app, token: token) == .ok)
            #expect(try await status("/api/quotas/test-declared", on: app, token: token) == .ok)
        }
    }
}
