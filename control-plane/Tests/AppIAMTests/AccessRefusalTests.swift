import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// What a refused request says (#2038), and that "Check someone's access" agrees
/// with it.
@Suite("Access refusals", .serialized, .postgresFixture)
struct AccessRefusalTests {
    private struct Refused: Decodable {
        let reason: String
        let refusal: AccessExplanation?
    }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let vm: VM
        let node: IAMNode
        /// May read the project's VMs and nothing else.
        let viewer: User
        /// May do everything in the project, its policies included.
        let admin: User
        /// In the organization, without access to the project.
        let member: User

        func send(_ method: HTTPMethod, _ path: String, _ body: some Content, as token: String) async throws
            -> TestingHTTPResponse
        {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(body, as: .json)
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func restart(as user: User, restriction: CredentialRestriction = .unrestricted) async throws -> Refused {
            let token = try await user.generateAPIKey(on: app.db, restriction: restriction)
            let response = try await send(.POST, "/api/vms/\(node.id)/restart", [String: String](), as: token)
            #expect(response.status == .forbidden, "\(response.body.string)")
            return try response.content.decode(Refused.self)
        }

        /// What the project's admin reads about somebody's access.
        func check(_ user: User, _ action: String) async throws -> (allowed: Bool, why: AccessExplanation?) {
            struct Response: Decodable {
                let results: [String: Bool]
                let explanations: [String: AccessExplanation]?
            }
            let response = try await send(
                .POST, "/api/authorization/check",
                AuthorizationController.CheckRequest(
                    checks: [.init(key: "it", action: action, node: node)],
                    principal: .init(type: .user, id: user.requireID()), explain: true),
                as: admin.generateAPIKey(on: app.db))
            try #require(response.status == .ok, "\(response.body.string)")
            let answer = try response.content.decode(Response.self)
            return (try #require(answer.results["it"]), answer.explanations?["it"])
        }

        func block(_ name: String, _ action: String) async throws -> UUID {
            let policy = AccessPolicy(
                organizationID: try organization.requireID(), name: name, effect: .block, permissions: [action],
                everyone: true)
            try await policy.create(on: app.db)
            try await AccessPolicyStore.insertNames(
                of: policy, who: [], places: [IAMNode(type: .project, id: project.requireID())], on: app.db)
            return try policy.requireID()
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.iamDecisionLogConfig.recordDecisions = true
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            let project = try await builder.createProject(name: "Shop", description: "", organization: organization)
            func person(_ name: String, _ role: IAMRole?) async throws -> User {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: "member")
                if let role {
                    try await RoleBindingService.grant(
                        principalType: .user, principalID: user.requireID(), role: role, nodeType: .project,
                        nodeID: project.requireID(), createdBy: nil, on: app.db)
                }
                return user
            }
            let vm = try await builder.createVM(name: "web", project: project)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, project: project, vm: vm,
                    node: IAMNode(type: .virtualMachine, id: vm.requireID()), viewer: person("vera", .viewer),
                    admin: person("adam", .admin), member: person("mia", nil)))
        }
    }

    @Test("Without a policy, the refusal names the permission and the resource")
    func noPolicy() async throws {
        try await withFixture { fixture in
            let refused = try await fixture.restart(as: fixture.viewer)
            #expect(refused.refusal == AccessExplanation(permission: "vm:restart", cause: .noPolicy))
            #expect(refused.reason == "This takes vm:restart on the VM web, and no policy gives you that.")

            let check = try await fixture.check(fixture.viewer, "vm:restart")
            #expect(!check.allowed && check.why == refused.refusal)

            // Explaining asks more questions, and none of them was the caller's.
            await fixture.app.iamDecisionRecorder.flush()
            let logged = try await IAMDecisionLog.query(on: fixture.app.db)
                .filter(\.$subject == IAMPrincipal.user(fixture.viewer.requireID()).subject).all()
            #expect(logged.map(\.action) == ["vm:restart"])
        }
    }

    @Test("A policy that blocks is named to whoever may read the policies there")
    func blocked() async throws {
        try await withFixture { fixture in
            let id = try await fixture.block("freeze", "vm:restart")
            let named = try await fixture.restart(as: fixture.admin)
            let expected = AccessExplanation(
                permission: "vm:restart", cause: .blocked,
                policies: [.init(kind: .policy, id: id, name: "freeze")])
            #expect(named.refusal == expected)
            #expect(named.reason == "This takes vm:restart on the VM web, and the policy 'freeze' blocks that.")

            let hidden = try await fixture.restart(as: fixture.viewer)
            #expect(hidden.refusal == AccessExplanation(permission: "vm:restart", cause: .blocked))
            #expect(hidden.reason.contains("a policy blocks that") && !hidden.reason.contains("freeze"))

            // An admin who checks sees the name for both.
            for user in [fixture.admin, fixture.viewer] {
                let check = try await fixture.check(user, "vm:restart")
                #expect(!check.allowed && check.why == expected)
            }
        }
    }

    @Test("Whoever can't see the resource learns nothing about it")
    func notVisible() async throws {
        try await withFixture { fixture in
            _ = try await fixture.block("freeze", "vm:restart")
            let refused = try await fixture.restart(as: fixture.member)
            #expect(refused.refusal == nil)
            #expect(refused.reason == "Insufficient permissions for this operation")
        }
    }

    @Test("An API key that doesn't cover it is named as the limit, not a policy")
    func credential() async throws {
        try await withFixture { fixture in
            let refused = try await fixture.restart(as: fixture.admin, restriction: .readOnly)
            #expect(refused.refusal == AccessExplanation(permission: "vm:restart", cause: .credential))
            #expect(refused.reason == "This takes vm:restart, and your API key doesn't cover that.")

            // A key for another place says the same, whether or not the VM exists for it.
            let elsewhere = try await fixture.builder.createProject(
                name: "Lab", description: "", organization: fixture.organization)
            let scoped = try CredentialRestriction.validated(
                actions: ["*"], nodeType: IAMNodeType.project.rawValue, nodeID: elsewhere.requireID())
            let outside = try await fixture.restart(as: fixture.admin, restriction: scoped)
            #expect(outside.refusal?.cause == .credential)
            #expect(outside.reason == "This takes vm:restart, and your API key doesn't cover that here.")
        }
    }

    @Test("Checking someone's access names what allows it, and sees accounts that can't act")
    func checkSomeone() async throws {
        try await withFixture { fixture in
            let allowed = try await fixture.check(fixture.viewer, "vm:read")
            #expect(allowed.allowed && allowed.why?.cause == .policy)
            #expect(allowed.why?.policies.map(\.name) == ["vera-viewer-shop"])

            fixture.viewer.disabledAt = Date()
            try await fixture.viewer.save(on: fixture.app.db)
            let disabled = try await fixture.check(fixture.viewer, "vm:read")
            #expect(!disabled.allowed && disabled.why?.cause == .inactive)
        }
    }

    @Test("A platform page says which permission it takes")
    func platform() async throws {
        try await withFixture { fixture in
            let response = try await fixture.send(
                .GET, "/api/audit-events", [String: String](),
                as: fixture.admin.generateAPIKey(on: fixture.app.db))
            #expect(response.status == .forbidden, "\(response.body.string)")
            let refused = try response.content.decode(Refused.self)
            #expect(refused.refusal?.cause == .systemAdministrator)
            #expect(refused.refusal?.permission == "platform:readAuditEvents")
        }
    }
}
