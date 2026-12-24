import Fluent
import Foundation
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

    /// Every registered read, asked by callers whose scope is empty or nearly
    /// so. That is where a handler returns early, or loops over no rows, before
    /// it reaches the evaluator, and where the assertion would turn a correct
    /// empty page into a 500.
    @Test("No registered read trips the assertion for a caller with little to see")
    func registeredReadsDecide() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Assertion Scan Org")
            let project = try await builder.createProject(
                name: "Assertion Scan Project", description: "Scan", organization: organization)
            let folder = try await builder.createOU(
                name: "Assertion Scan Folder", description: "Scan", organization: organization)
            let platformRole = try #require(
                try await IAMRoleDefinition.query(on: app.db)
                    .filter(\.$ownerType == IAMRoleOwnerType.platform.rawValue).first())

            let outsider = try await builder.createUser(
                username: "scan-outsider", email: "scan-outsider@example.com")
            let member = try await builder.createUser(username: "scan-member", email: "scan-member@example.com")
            try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
            let admin = try await builder.createUser(
                username: "scan-admin", email: "scan-admin@example.com", isSystemAdmin: true)

            let known: [String: UUID] = [
                "organizationID": try organization.requireID(),
                "projectID": try project.requireID(),
                "ouID": try folder.requireID(),
                "roleID": try platformRole.requireID(),
            ]
            var paths: [String] = []
            for route in app.routes.all where route.method == .GET && route.path.first?.description == "api" {
                let path =
                    "/"
                    + route.path.map { component -> String in
                        guard case .parameter(let name) = component else { return component.description }
                        return (known[name] ?? UUID()).uuidString
                    }.joined(separator: "/")
                paths.append(path)
            }
            #expect(paths.count > 100)
            #expect(paths.contains("/api/iam/roles/\(try platformRole.requireID().uuidString)"))

            for caller in [outsider, member, admin] {
                let token = try await caller.generateAPIKey(on: app.db)
                for path in paths {
                    try await app.test(.GET, path + "?q=nothing") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    } afterResponse: { res in
                        #expect(
                            !res.body.string.contains("evaluated no authorization decision"),
                            "\(caller.username): GET \(path)")
                    }
                }
            }
        }
    }
}
