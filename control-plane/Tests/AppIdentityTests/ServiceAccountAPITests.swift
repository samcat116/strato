import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The service-account and workload-registry APIs (issue #491).
@Suite("Service Account API Tests", .serialized, .postgresFixture)
final class ServiceAccountAPITests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            // Other suites set process-wide discovery overrides for their fake IdPs.
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "OIDC_DISCOVERY_ALLOWED_HOSTS")
            environment.removeValue(forKey: "OIDC_DISCOVERY_ALLOWED_SUFFIXES")
            try await configure(app, environmentVariables: environment)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private struct Env {
        let org: Organization
        let project: Project
        /// Org admin (holds an admin binding on the org).
        let adminToken: String
        /// A bare org member: no bindings, no project access.
        let memberToken: String
    }

    private func makeEnv(_ app: Application, prefix: String) async throws -> Env {
        let builder = TestDataBuilder(db: app.db)
        let org = try await builder.createOrganization(name: "\(prefix) Org")
        let project = try await builder.createProject(
            name: "\(prefix) Project", description: "d", organization: org)

        let admin = try await builder.createUser(
            username: "\(prefix)-admin", email: "\(prefix)-admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")

        let member = try await builder.createUser(
            username: "\(prefix)-member", email: "\(prefix)-member@example.com")
        try await builder.addUserToOrganization(user: member, organization: org, role: "member")

        return Env(
            org: org,
            project: project,
            adminToken: try await admin.generateAPIKey(on: app.db),
            memberToken: try await member.generateAPIKey(on: app.db)
        )
    }

    private struct CreateBody: Content {
        let name: String
        var description: String? = nil
    }

    private struct RoleBody: Content {
        let role: String
    }

    private struct SpiffeBody: Content {
        let spiffeId: String
    }

    private struct RegisterWorkloadBody: Content {
        let spiffeId: String
        let organizationId: UUID
        var displayName: String? = nil
    }

    // MARK: - CRUD

    @Test("Service account CRUD round-trips, and creating one grants nothing on it")
    func crud() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "crud")
            let projectID = try env.project.requireID()
            var accountID: UUID!

            try await app.test(.POST, "/api/projects/\(projectID)/service-accounts") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(CreateBody(name: "ci-deployer", description: "deploys"))
            } afterResponse: { res in
                #expect(res.status == .created)
                let account = try res.content.decode(
                    ServiceAccountController.ServiceAccountResponse.self)
                #expect(account.name == "ci-deployer")
                #expect(account.description == "deploys")
                #expect(account.projectId == projectID)
                #expect(account.projectRoles.isEmpty)
                accountID = account.id
            }

            // Creating it gives its creator no role on it (STR-582).
            #expect(try await grantsOnSingleResources(on: app.db) == [])

            // A duplicate name in the same project conflicts.
            try await app.test(.POST, "/api/projects/\(projectID)/service-accounts") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(CreateBody(name: "ci-deployer"))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            try await app.test(.GET, "/api/projects/\(projectID)/service-accounts") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let accounts = try res.content.decode(
                    [ServiceAccountController.ServiceAccountResponse].self)
                #expect(accounts.map(\.name) == ["ci-deployer"])
            }

            try await app.test(.PATCH, "/api/service-accounts/\(accountID!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(["description": "still deploys"])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let account = try res.content.decode(
                    ServiceAccountController.ServiceAccountResponse.self)
                #expect(account.description == "still deploys")
            }

            try await app.test(.DELETE, "/api/service-accounts/\(accountID!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await ServiceAccount.find(accountID, on: app.db) == nil)
            // Its bindings were cleaned up.
            let leftover = try await RoleBindingService.activeBindings(
                nodeType: .serviceAccount, nodeID: accountID, on: app.db)
            #expect(leftover.isEmpty)
        }
    }

    @Test("A bare member can neither create nor read service accounts")
    func memberDenied() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "denied")
            let projectID = try env.project.requireID()
            let account = ServiceAccount(name: "hidden", projectID: projectID)
            try await account.save(on: app.db)

            try await app.test(.POST, "/api/projects/\(projectID)/service-accounts") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.memberToken)
                try req.content.encode(CreateBody(name: "nope"))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            try await app.test(.GET, "/api/service-accounts/\(try account.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.memberToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Project role

    @Test("Setting the project role writes a guardrail-checked binding the evaluator honors")
    func projectRole() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "role")
            let projectID = try env.project.requireID()
            let account = ServiceAccount(name: "roled", projectID: projectID)
            try await account.save(on: app.db)
            let accountID = try account.requireID()

            try await app.test(.PUT, "/api/service-accounts/\(accountID)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(RoleBody(role: "editor"))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let projectNode = IAMNode(type: .project, id: projectID)
            #expect(
                try await WhoCanService.can(
                    principalType: .serviceAccount, principalID: accountID,
                    action: "vm:create", node: projectNode, app: app, on: app.db))

            // Replacing narrows: editor → viewer leaves exactly one binding.
            try await app.test(.PUT, "/api/service-accounts/\(accountID)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(RoleBody(role: "viewer"))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let bindings = try await RoleBindingService.activeBindings(
                principalType: .serviceAccount, principalID: accountID, on: app.db)
            #expect(bindings.count == 1)
            #expect(
                try await WhoCanService.can(
                    principalType: .serviceAccount, principalID: accountID,
                    action: "vm:create", node: projectNode, app: app, on: app.db) == false)

            // An unknown role is a 400, and a bare member may not grant.
            try await app.test(.PUT, "/api/service-accounts/\(accountID)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(RoleBody(role: "owner"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            try await app.test(.PUT, "/api/service-accounts/\(accountID)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.memberToken)
                try req.content.encode(RoleBody(role: "viewer"))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            try await app.test(.DELETE, "/api/service-accounts/\(accountID)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(
                try await RoleBindingService.activeBindings(
                    principalType: .serviceAccount, principalID: accountID, on: app.db
                ).isEmpty)
        }
    }

    // MARK: - Outside identities

    private typealias TrustBody = ServiceAccountController.CreateOIDCTrustRequest
    private typealias Trust = ServiceAccountController.OIDCTrustResponse

    @Test("Operator overrides replace built-ins, allow named suffixes and set the default audience")
    func trustConfiguration() async throws {
        let config = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "OIDC_DISCOVERY_ALLOWED_HOSTS": "ci.example.com",
                "OIDC_DISCOVERY_ALLOWED_SUFFIXES": ".example.org",
                "STRATO_PUBLIC_URL": "https://strato.example.com/",
            ], for: .testing)
        func trust(_ issuer: String) throws -> ServiceAccountOIDCTrust {
            try TrustBody(name: "ci", issuer: issuer, subject: "repo:org@1/repo@2:environment:prod")
                .trust(accountID: UUID(), creator: .serviceAccount(UUID()), configuration: config)
        }
        #expect(try trust("https://ci.example.com").audience == "https://strato.example.com")
        #expect(try trust("https://jobs.example.org/tenant/").issuer == "https://jobs.example.org/tenant/")
        #expect(throws: Abort.self) { try trust("https://token.actions.githubusercontent.com") }
        #expect(throws: Abort.self) { try trust("https://otherexample.org") }
    }

    @Test("Only a project policy writer can attach or remove a trust, and both changes are audited")
    func oidcTrusts() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "trust")
            let projectID = try env.project.requireID()
            let account = ServiceAccount(name: "ci", projectID: projectID)
            let other = ServiceAccount(name: "other", projectID: projectID)
            try await account.save(on: app.db)
            try await other.save(on: app.db)
            let id = try account.requireID()
            let path = "/api/service-accounts/\(id)/oidc-trusts"
            let builder = TestDataBuilder(db: app.db)
            let editor = try await builder.createUser(username: "editor", email: "editor@example.com")
            try await builder.addUserToOrganization(user: editor, organization: env.org, role: "member")
            try await RoleBindingService.grant(
                principalType: .user, principalID: editor.requireID(), role: .editor,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)
            let editorToken = try await editor.generateAPIKey(on: app.db)
            let body = TrustBody(
                name: "release", issuer: "https://token.actions.githubusercontent.com",
                subject: "repo:org/repo:environment:production", claims: ["repository_id": "123"])
            var created: Trust?
            for (token, expected) in [
                (editorToken, HTTPStatus.forbidden), (env.adminToken, .created),
                (env.adminToken, .conflict),
            ] {
                try await app.test(.POST, path) { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(body)
                } afterResponse: { res in
                    #expect(res.status == expected)
                    if expected == .created { created = try res.content.decode(Trust.self) }
                }
            }
            let trust = try #require(created)
            #expect(trust.serviceAccountId == id)
            #expect(trust.name == body.name)
            #expect(trust.subject == body.subject)
            #expect(trust.issuer == body.issuer)
            #expect(trust.claims == body.claims)
            #expect(trust.audience == OAuthController.publicOrigin(configuration: app.controlPlaneConfiguration))
            #expect(trust.createdAt != nil)
            #expect(trust.lastUsedAt == nil)
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = .init(token: editorToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let list = try res.content.decode([Trust].self)
                #expect(list.map(\.id) == [trust.id])
                #expect(list.first?.claims == body.claims)
            }
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = .init(token: env.memberToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            for (accountID, token, expected) in [
                (id, editorToken, HTTPStatus.forbidden), (try other.requireID(), env.adminToken, .notFound),
                (id, env.adminToken, .noContent),
            ] {
                try await app.test(.DELETE, "/api/service-accounts/\(accountID)/oidc-trusts/\(trust.id)") { req in
                    req.headers.bearerAuthorization = .init(token: token)
                } afterResponse: { res in
                    #expect(res.status == expected)
                }
            }
            #expect(try await ServiceAccountOIDCTrust.find(trust.id, on: app.db) == nil)
            let events = try await AuditEvent.query(on: app.db).filter(\.$resourceID == trust.id.uuidString).all()
            #expect(
                Set(events.map(\.eventType)) == [
                    AuditEventType.oidcTrustCreated.rawValue, AuditEventType.oidcTrustDeleted.rawValue,
                ])
            #expect(events.count == 2)
            #expect(events.allSatisfy { $0.userID?.uuidString == trust.createdBy })
        }
    }

    @Test("A trust requires a precise identity and an operator-approved HTTPS issuer")
    func invalidTrusts() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "invalid-trust")
            let account = ServiceAccount(name: "ci", projectID: try env.project.requireID())
            try await account.save(on: app.db)
            let github = "https://token.actions.githubusercontent.com"
            let legacy = "repo:org/repo:ref:refs/heads/main"
            let cases: [(TrustBody, String)] = [
                (.init(name: "ci", issuer: github, subject: nil), "subject"),
                (.init(name: "ci", issuer: github, subject: " "), "subject"),
                (.init(name: "ci", issuer: github, subject: legacy), "repository_id"),
                (.init(name: "ci", issuer: github, subject: "repo:org/repo@42:environment:prod"), "owner"),
                (.init(name: "ci", issuer: github, subject: legacy + "@1/foo@2"), "repository_id"),
                (.init(name: "ci", issuer: github, subject: legacy, claims: ["repository_id": "abc"]), "numeric"),
                (.init(name: "ci", issuer: github, subject: "repo:org@1/repo@2:ref:*"), "Wildcard"),
                (.init(name: "ci", issuer: "https://gitlab.com", subject: "ci", audience: "?"), "Wildcard"),
                (.init(name: "ci", issuer: "https://gitlab.com", subject: "ci", claims: ["ref": "*"]), "Wildcard"),
                (.init(name: "ci", issuer: "http://gitlab.com", subject: "ci"), "HTTPS"),
                (.init(name: "ci", issuer: "https://example.invalid", subject: "ci"), "allowed"),
                (.init(name: "ci", issuer: "https://gitlab.com/#part", subject: "ci"), "fragment"),
            ]
            for (body, reason) in cases {
                try await app.test(.POST, "/api/service-accounts/\(try account.requireID())/oidc-trusts") { req in
                    req.headers.bearerAuthorization = .init(token: env.adminToken)
                    try req.content.encode(body)
                } afterResponse: { res in
                    #expect(res.status == .badRequest)
                    #expect(res.body.string.contains(reason))
                }
            }
            #expect(try await ServiceAccountOIDCTrust.query(on: app.db).count() == 0)
        }
    }

    @Test("Trust names are account scoped, the count is bounded and deletion cascades")
    func trustLimitAndCascade() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "trust-limit")
            let projectID = try env.project.requireID()
            for name in ["build", "deploy"] {
                let account = ServiceAccount(name: name, projectID: projectID)
                try await account.save(on: app.db)
                let path = "/api/service-accounts/\(try account.requireID())/oidc-trusts"
                for i in 0...(name == "build" ? ServiceAccountOIDCTrust.limit : 0) {
                    try await app.test(.POST, path) { req in
                        req.headers.bearerAuthorization = .init(token: env.adminToken)
                        try req.content.encode(
                            TrustBody(
                                name: "ci-\(i)", issuer: "https://token.actions.githubusercontent.com",
                                subject: "repo:org@123/repo@456:environment:env-\(i)", audience: "custom"))
                    } afterResponse: { res in
                        if i == ServiceAccountOIDCTrust.limit {
                            #expect(res.status == .conflict)
                        } else {
                            #expect(res.status == .created)
                            let trust = try res.content.decode(Trust.self)
                            #expect(trust.audience == "custom")
                        }
                    }
                }
            }
            #expect(try await ServiceAccountOIDCTrust.query(on: app.db).count() == ServiceAccountOIDCTrust.limit + 1)
            let build = try #require(try await ServiceAccount.query(on: app.db).filter(\.$name == "build").first())
            try await app.test(.DELETE, "/api/service-accounts/\(try build.requireID())") { req in
                req.headers.bearerAuthorization = .init(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await ServiceAccountOIDCTrust.query(on: app.db).count() == 1)
        }
    }

    // MARK: - Registrations

    @Test("SPIFFE registrations attach to the account and enforce registry uniqueness")
    func registrations() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "spiffe")
            let projectID = try env.project.requireID()
            let account = ServiceAccount(name: "registered", projectID: projectID)
            try await account.save(on: app.db)
            let accountID = try account.requireID()
            var registrationID: UUID!

            try await app.test(.POST, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(SpiffeBody(spiffeId: "spiffe://strato.local/sa/registered"))
            } afterResponse: { res in
                #expect(res.status == .created)
                let registration = try res.content.decode(
                    ServiceAccountController.WorkloadRegistrationResponse.self)
                #expect(registration.kind == "service_account")
                #expect(registration.serviceAccountId == accountID)
                registrationID = registration.id
            }

            // The registry resolves the identity to the account's principal.
            let resolved = try await WorkloadRegistry.resolve(
                spiffeID: "spiffe://strato.local/sa/registered", on: app.db)
            #expect(resolved == .serviceAccount(id: accountID))

            // Not a SPIFFE URI → 400; an already-registered URI → 409; the
            // reserved agent namespace → 400 (identity squatting on an
            // enrolled-but-unconnected node would deny it onboarding).
            try await app.test(.POST, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(SpiffeBody(spiffeId: "https://not-spiffe.example"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            try await app.test(.POST, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(SpiffeBody(spiffeId: "spiffe://strato.local/agent/node-a"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            // Attaching an identity is grant-shaped: a project *editor* can
            // update the account but may not register identities to it.
            let builder = TestDataBuilder(db: app.db)
            let editor = try await builder.createUser(
                username: "spiffe-editor", email: "spiffe-editor@example.com")
            try await builder.addUserToOrganization(user: editor, organization: env.org, role: "member")
            try await RoleBindingService.grant(
                principalType: .user, principalID: editor.id!, role: .editor,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)
            let editorToken = try await editor.generateAPIKey(on: app.db)
            try await app.test(.PATCH, "/api/service-accounts/\(accountID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: editorToken)
                try req.content.encode(["description": "editors may edit"])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            try await app.test(.POST, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: editorToken)
                try req.content.encode(SpiffeBody(spiffeId: "spiffe://strato.local/sa/editor-try"))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            try await app.test(.POST, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(SpiffeBody(spiffeId: "spiffe://strato.local/sa/registered"))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            try await app.test(.GET, "/api/service-accounts/\(accountID)/registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let registrations = try res.content.decode(
                    [ServiceAccountController.WorkloadRegistrationResponse].self)
                #expect(registrations.count == 1)
            }

            try await app.test(
                .DELETE, "/api/service-accounts/\(accountID)/registrations/\(registrationID!)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(
                try await WorkloadRegistry.resolve(
                    spiffeID: "spiffe://strato.local/sa/registered", on: app.db) == nil)
        }
    }

    @Test("Deleting a project sweeps its service accounts' bindings on both sides")
    func projectDeleteSweepsServiceAccountBindings() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "prjdel")
            let projectID = try env.project.requireID()
            var accountID: UUID!

            // One binding on the account's node, and a project role so a held
            // binding exists too.
            try await app.test(.POST, "/api/projects/\(projectID)/service-accounts") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(CreateBody(name: "doomed"))
            } afterResponse: { res in
                #expect(res.status == .created)
                accountID = try res.content.decode(
                    ServiceAccountController.ServiceAccountResponse.self
                ).id
            }
            try await RoleBindingService.grant(
                principalType: .user, principalID: UUID(), role: .admin,
                nodeType: .serviceAccount, nodeID: accountID, createdBy: nil, on: app.db)
            try await app.test(.PUT, "/api/service-accounts/\(accountID!)/project-role") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(RoleBody(role: "viewer"))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            try await app.test(.DELETE, "/api/projects/\(projectID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent || res.status == .ok)
            }

            // The account cascaded away with the project — and neither the
            // binding on its node nor the binding it held survived.
            #expect(try await ServiceAccount.find(accountID, on: app.db) == nil)
            let onNode = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.serviceAccount.rawValue)
                .filter(\.$nodeID == accountID)
                .count()
            let held = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.serviceAccount.rawValue)
                .filter(\.$principalID == accountID)
                .count()
            #expect(onNode == 0)
            #expect(held == 0)
        }
    }

    // MARK: - Registry admin surface + workload grants

    @Test("The registry surface is system-admin only; workload grants ride the project gate")
    func workloadRegistryAndGrants() async throws {
        try await withApp { app in
            let env = try await makeEnv(app, prefix: "wlreg")
            let orgID = try env.org.requireID()
            let projectID = try env.project.requireID()

            let builder = TestDataBuilder(db: app.db)
            let sysAdmin = try await builder.createUser(
                username: "wlreg-root", email: "wlreg-root@example.com", isSystemAdmin: true)
            let sysAdminToken = try await sysAdmin.generateAPIKey(on: app.db)

            // Org admin is not enough for the registry surface.
            try await app.test(.GET, "/api/workload-registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            var registrationID: UUID!
            try await app.test(.POST, "/api/workload-registrations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: sysAdminToken)
                try req.content.encode(
                    RegisterWorkloadBody(
                        spiffeId: "spiffe://acme.example/batch/uploader",
                        organizationId: orgID,
                        displayName: "Uploader"))
            } afterResponse: { res in
                #expect(res.status == .created)
                let registration = try res.content.decode(
                    ServiceAccountController.WorkloadRegistrationResponse.self)
                #expect(registration.kind == "workload")
                #expect(registration.organizationId == orgID)
                registrationID = registration.id
            }

            // Grant it a custom project role by canonical id (org admin holds
            // iam:setPolicy). This is the same bindable-role vocabulary the
            // VM instance-identity UI consumes.
            var roleID: UUID!
            app.acceptsOlderRules = true
            try await app.test(.POST, "/api/iam/roles") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(
                    RoleController.CreateRoleRequest(
                        name: "workload-reader",
                        description: nil,
                        ownerType: .project,
                        ownerId: projectID,
                        actions: ["project:read"],
                        cedarText: nil,
                        id: nil))
            } afterResponse: { res in
                #expect(res.status == .created)
                roleID = try res.content.decode(RoleController.RoleDTO.self).id
            }
            try await app.test(
                .PUT, "/api/projects/\(projectID)/workload-grants/\(registrationID!)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
                try req.content.encode(RoleBody(role: roleID.uuidString))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let projectNode = IAMNode(type: .project, id: projectID)
            #expect(
                try await WhoCanService.can(
                    principalType: .workload, principalID: registrationID,
                    action: "project:read", node: projectNode, app: app, on: app.db))

            // The ordinary project-access listing now includes workload
            // principals, so a project admin can render and edit the binding
            // without access to the system-admin registry inventory.
            try await app.test(.GET, "/api/projects/\(projectID)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: env.adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let members = try res.content.decode(
                    ProjectMemberController.ProjectMembersResponse.self)
                let workload = try #require(
                    members.workloads.first { $0.registrationId == registrationID })
                #expect(workload.spiffeId == "spiffe://acme.example/batch/uploader")
                #expect(workload.displayName == "Uploader")
                #expect(workload.role == roleID)
                #expect(workload.roleDisplayName == "workload-reader")
            }

            // Deleting the registration deletes the principal and its grants.
            try await app.test(.DELETE, "/api/workload-registrations/\(registrationID!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: sysAdminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(
                try await RoleBindingService.activeBindings(
                    principalType: .workload, principalID: registrationID, on: app.db
                ).isEmpty)
        }
    }
}
