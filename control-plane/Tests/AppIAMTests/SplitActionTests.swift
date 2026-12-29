import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Jobs that got a permission of their own (#2004): the wider permission still
/// includes them, so whatever names it decides as it did when they were one.
@Suite("Split Actions", .serialized, .postgresFixture)
struct SplitActionTests {
    private static let jobs = IAMRoleRegistry.splitActions.sorted { $0.key < $1.key }
        .map { (job: $0.key, wider: $0.value) }

    // MARK: - Lists of permissions

    @Test("A job applies where the wider permission does, and in the same shortcuts and service")
    func sameShape() {
        for (job, wider) in Self.jobs {
            #expect(IAMRoleRegistry.allActions.contains(job) && IAMRoleRegistry.allActions.contains(wider))
            #expect(CedarSchemaBuilder.resourceTypes(for: job) == CedarSchemaBuilder.resourceTypes(for: wider))
            #expect(IAMRoleRegistry.roles(granting: job) == IAMRoleRegistry.roles(granting: wider))
        }
    }

    @Test("Every entry from before the split covers a job exactly if it covers the wider permission")
    func oldEntries() throws {
        let services = IAMRoleRegistry.actionServices
        let old =
            IAMRoleRegistry.allActions.subtracting(IAMRoleRegistry.splitActions.keys)
            .union(services.map { "\($0):*" }).union(["*"])
        let sets = IAMRole.allCases.map(\.rawValue)
        let shortcuts = sets + services.flatMap { service in sets.map { "\(service):\($0)" } }
        for (job, wider) in Self.jobs {
            for entry in old.union(shortcuts) {
                let permission = PolicyPermission(entry)
                #expect(permission.covers(job) == permission.covers(wider), "\(entry), \(job)")
            }
            for pattern in old {
                #expect(
                    GuardrailRendering.patternsCover([pattern], action: job)
                        == GuardrailRendering.patternsCover([pattern], action: wider), "\(pattern), \(job)")
            }
            #expect(PolicyPermission(job).covers(job) && !PolicyPermission(job).covers(wider))
            #expect(!GuardrailRendering.patternsCover([job], action: wider))
        }
    }

    // MARK: - Cedar text

    /// Every way to write a rule about `org:update` that came to mind. None of
    /// them knows of a job.
    private static let oldTexts = [
        #"permit (principal, action == Action::"org:update", resource);"#,
        #"permit (principal, action in [Action::"org:update", Action::"org:delete"], resource);"#,
        #"permit (principal, action in Action::"svc:org", resource);"#,
        #"permit (principal, action in [Action::"org:read"], resource);"#,
        #"permit (principal, action, resource) when { action == Action::"org:update" };"#,
        #"permit (principal, action, resource) unless { action == Action::"org:update" };"#,
        #"permit (principal, action, resource) when { action != Action::"org:update" };"#,
        #"permit (principal, action, resource) when { action in [Action::"org:update"] };"#,
        #"permit (principal, action, resource) when { [Action::"org:update"].contains(action) };"#,
        """
        // Not Action::"org:readAuditLog", which came later.
        @note("org:readAuditLog")
        permit (principal, action == Action::"org:update", resource) when { "org:readAuditLog" != "" };
        """,
        #"permit (principal, action, resource);"#,
    ]

    /// The answer of these policies about an action of someone without a role.
    private struct Asked {
        let set: any CedarCompiledPolicySet
        let roles = RoleDescriptor.seededDefaults()

        init(_ texts: [String]) throws {
            set = try SwiftCedarEngine().compile(
                schemaText: CedarSchemaBuilder.schemaText(roles: roles),
                policies: CedarPolicyAssembler.staticPolicies(roles: roles)
                    + texts.enumerated().map { CedarPolicySource(id: "policy-\($0)", text: $1) })
        }

        func about(_ action: String) throws -> CedarCheckDecision {
            let caller = CedarEntityUID(type: .user, id: UUID())
            let organization = CedarEntityUID(type: .organization, id: UUID())
            let decision = try set.authorize(
                principal: caller, action: action, resource: organization,
                context: .record(["grants": CedarRoleGrants().contextValue(roleIDs: Set(roles.map(\.id)))]),
                entitiesJSON: CedarText.json([
                    CedarEntity(
                        uid: caller, attrs: ["memberOfOrgs": .set([]), "systemAdmin": .bool(false)], parents: []),
                    CedarEntity(uid: organization, attrs: [:], parents: []),
                ]))
            #expect(decision.evaluationErrors.isEmpty)
            return decision
        }
    }

    @Test("Cedar text from before the split decides about a job as it does about the wider permission")
    func oldText() throws {
        let jobs = Self.jobs.filter { $0.wider == "org:update" }.map(\.job)
        for text in Self.oldTexts {
            let forbid = text.replacingOccurrences(of: "permit (", with: "forbid (")
            for texts in [[text], [Self.oldTexts.last!, forbid]] {
                let policies = try Asked(texts)
                let before = try policies.about("org:update")
                for job in jobs {
                    #expect(try policies.about(job) == before, "\(texts), \(job)")
                }
            }
        }
    }

    @Test("Cedar text can name a job alone, and speak of it as part of the wider permission")
    func newText() throws {
        let everything = Self.oldTexts.last!
        let onlyLog = try Asked([#"permit (principal, action == Action::"org:readAuditLog", resource);"#])
        #expect(try onlyLog.about("org:readAuditLog").allowed)
        #expect(try !onlyLog.about("org:update").allowed && !onlyLog.about("org:manageMembers").allowed)
        let escaped = try Asked([#"permit (principal, action == Action::"org:read\u{41}uditLog", resource);"#])
        #expect(try escaped.about("org:readAuditLog").allowed && !escaped.about("org:update").allowed)

        // The block names the job, the allow only the wider permission.
        let withoutLog = try Asked([
            #"permit (principal, action == Action::"org:update", resource);"#,
            #"forbid (principal, action == Action::"org:readAuditLog", resource);"#,
        ])
        let refused = try withoutLog.about("org:readAuditLog")
        #expect(!refused.allowed && refused.determiningPolicyIDs == ["policy-1"])
        #expect(try withoutLog.about("org:update").allowed && withoutLog.about("org:manageMembers").allowed)

        let part = try Asked([
            everything,
            """
            forbid (principal, action in [Action::"org:update"], resource)
            unless { action == Action::"org:readAuditLog" };
            """,
        ])
        #expect(try part.about("org:readAuditLog").allowed)
        #expect(try !part.about("org:update").allowed && !part.about("org:manageMembers").allowed)
    }

    // MARK: - Requests

    private struct Fixture {
        let app: Application
        let organization: Organization
        let organizationID: UUID

        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: String]? = nil, as token: String
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let body { try req.content.encode(body) }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func enrollments(as token: String) async throws -> Int {
            let response = try await send(
                .GET, "/api/agent-enrollments?organization_id=\(organizationID)", as: token)
            try #require(response.status == .ok, "\(response.body.string)")
            let page = try #require(
                try JSONSerialization.jsonObject(with: Data(response.body.string.utf8)) as? [String: Any])
            return try #require(page["items"] as? [Any]).count
        }

        /// The permissions whose job the caller can do, `org:update` included. A
        /// request that gets past its permission fails for another reason, or
        /// changes nothing that the next one looks at.
        func able(_ token: String) async throws -> Set<String> {
            let organization = "/api/organizations/\(organizationID)"
            let scope = ["organizationId": organizationID.uuidString]
            let spare = AgentEnrollment(
                agentName: "spare-\(UUID())", spiffeID: "spiffe://strato.local/agent/\(UUID())",
                organizationScope: .organization(organizationID))
            try await spare.save(on: app.db)
            let requests: [(String, HTTPMethod, String, [String: String]?)] = [
                ("org:update", .PUT, organization, ["name": "Acme"]),
                ("org:readAuditLog", .GET, "\(organization)/audit-events", nil),
                ("org:manageSignIn", .DELETE, "\(organization)/oidc-providers/\(UUID())", nil),
                ("org:manageMembers", .GET, "\(organization)/invitations", nil),
                (
                    "agent:manageEnrollments", .DELETE,
                    "/api/agent-enrollments/\(try spare.requireID())?skipSpireDeprovision=true", nil
                ),
                (
                    "agent:createSite", .POST, "/api/sites",
                    scope.merging(["name": "site-\(UUID().uuidString.prefix(8).lowercased())"]) { $1 }
                ),
                (
                    "agent:createFloatingIPPool", .POST, "/api/floating-ip-pools",
                    scope.merging(["name": "pool", "cidr": "192.0.2.0/28", "siteId": UUID().uuidString]) { $1 }
                ),
            ]
            var able: Set<String> = try await enrollments(as: token) > 0 ? ["agent:readEnrollments"] : []
            for (permission, method, path, body) in requests {
                let response = try await send(method, path, body, as: token)
                #expect(response.status.code < 500, "\(permission): \(response.body.string)")
                #expect(response.status != .unauthorized)
                if response.status != .forbidden { able.insert(permission) }
            }
            return able
        }
    }

    private static let all = Set(IAMRoleRegistry.splitActions.keys).union(["org:update"])
    private static func jobs(of wider: String) -> Set<String> {
        Set(jobs.filter { $0.wider == wider }.map(\.job)).union(wider == "org:update" ? [wider] : [])
    }

    private func withFixture(
        _ test: (Fixture, _ person: (String, IAMRole?) async throws -> User) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            let organizationID = try organization.requireID()
            try await AgentEnrollment(
                agentName: "waiting", spiffeID: "spiffe://strato.local/agent/waiting",
                organizationScope: .organization(organizationID)
            ).save(on: app.db)
            try await test(
                Fixture(app: app, organization: organization, organizationID: organizationID)
            ) { name, role in
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: "member")
                if let role {
                    try await RoleBindingService.grant(
                        principalType: .user, principalID: user.requireID(), role: role, nodeType: .organization,
                        nodeID: organizationID, createdBy: nil, on: app.db)
                }
                return user
            }
        }
    }

    private func policy(
        _ fixture: Fixture, _ effect: String, _ permissions: [String], for user: User, as admin: String
    ) async throws {
        var status: HTTPStatus?
        let body: [String: Any] = [
            "name": "\(effect)-\(UUID().uuidString.lowercased())", "effect": effect, "permissions": permissions,
            "who": [["type": "user", "id": try user.requireID().uuidString]],
            "where": [["type": "organization", "id": fixture.organizationID.uuidString]],
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        try await fixture.app.test(.POST, "/api/policies") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: admin)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: data)
        } afterResponse: {
            status = $0.status
        }
        try #require(status == .created)
    }

    @Test("Someone whose only policy allows one job can do that job and no other")
    func oneJob() async throws {
        try await withFixture { fixture, person in
            let admin = try await person("olga", .admin)
            let token = try await admin.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.able(token) == Self.all)
            for (index, (job, _)) in Self.jobs.enumerated() {
                let user = try await person("one-\(index)", nil)
                try await policy(fixture, "allow", [job], for: user, as: token)
                #expect(try await fixture.able(user.generateAPIKey(on: fixture.app.db)) == [job])
            }
        }
    }

    @Test("What names a wider permission allows and blocks its jobs, whatever it is")
    func widerPermission() async throws {
        try await withFixture { fixture, person in
            let db = fixture.app.db
            let organization = IAMNode(type: .organization, id: fixture.organizationID)
            let admin = try await person("olga", .admin)
            let token = try await admin.generateAPIKey(on: db)

            for (index, wider) in ["org:update", "agent:manage"].enumerated() {
                let jobs = Self.jobs(of: wider)
                let rest = Self.all.subtracting(jobs)

                // Allowed by a policy.
                let user = try await person("policy-\(index)", nil)
                try await policy(fixture, "allow", [wider], for: user, as: token)
                #expect(try await fixture.able(user.generateAPIKey(on: db)) == jobs)

                // Allowed by a custom role that was stored before the split.
                let roleID = UUID()
                try await IAMRoleDefinition(
                    id: roleID, name: "role-\(index)", ownerType: .organization, ownerID: fixture.organizationID,
                    cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: [wider]),
                    actions: [wider], managed: false
                ).create(on: db)
                try await fixture.app.cedarPolicySet.rebuild(
                    version: PolicySetVersionService.bump(reason: "test", on: db), on: db)
                let holder = try await person("role-\(index)", nil)
                try await RoleBindingService.grant(
                    principalType: .user, principalID: holder.requireID(), roleID: roleID,
                    nodeType: .organization, nodeID: fixture.organizationID, createdBy: nil, on: db)
                #expect(try await fixture.able(holder.generateAPIKey(on: db)) == jobs)

                // An API key limited to it.
                let key = try await admin.generateAPIKey(
                    on: db, name: "limited",
                    restriction: CredentialRestriction.validated(
                        actions: [wider, "org:read"], nodeType: nil, nodeID: nil))
                #expect(try await fixture.able(key) == jobs)

                // Blocked by a policy, a guardrail, and Cedar text of either kind.
                let blocked = try await person("blocked-\(index)", .admin)
                try await policy(fixture, "block", [wider], for: blocked, as: token)
                #expect(try await fixture.able(blocked.generateAPIKey(on: db)) == rest)

                let limited = try await person("guardrail-\(index)", .admin)
                let written = try await person("text-\(index)", .admin)
                let key2 = try await limited.generateAPIKey(on: db)
                let key3 = try await written.generateAPIKey(on: db)
                _ = try await GuardrailStore.create(
                    name: "guardrail-\(index)", description: nil, effect: nil, node: organization, actions: [wider],
                    principalMatch: .user(limited.requireID()), resourceMatch: .any, createdBy: nil, on: db)
                _ = try await GuardrailStore.createAuthored(
                    name: "text-\(index)", description: nil, node: organization,
                    cedarText: """
                        forbid (principal, action, resource in \(organization.cedarUID.cedarLiteral))
                        when {
                            principal in \(IAMPrincipal.user(try written.requireID()).cedarUID.cedarLiteral) &&
                            action == Action::"\(wider)"
                        };
                        """,
                    createdBy: nil, engine: SwiftCedarEngine(), on: db)
                try await fixture.app.cedarPolicySet.rebuild(
                    version: PolicySetVersionService.bump(reason: "test", on: db), on: db)
                #expect(try await fixture.able(key2) == rest)
                #expect(try await fixture.able(key3) == rest)
            }
        }
    }

    @Test("Whoever has the wider permission can lose one of its jobs, and is still found for the others")
    func blockedJob() async throws {
        try await withFixture { fixture, person in
            let db = fixture.app.db
            let admin = try await person("olga", .admin)
            let user = try await person("mia", nil)
            let token = try await admin.generateAPIKey(on: db)
            try await policy(fixture, "allow", ["org:update"], for: user, as: token)
            try await policy(fixture, "block", ["org:readAuditLog"], for: user, as: token)
            #expect(
                try await fixture.able(user.generateAPIKey(on: db))
                    == Self.jobs(of: "org:update").subtracting(["org:readAuditLog"]))

            let node = IAMNode(type: .organization, id: fixture.organizationID)
            for (action, blocked) in [("org:manageSignIn", false), ("org:readAuditLog", true)] {
                let answer = try await WhoCanService.whoCan(action: action, node: node, app: fixture.app, on: db)
                let entry = try #require(try answer.principals.first { try $0.principal.id == user.requireID() })
                #expect(entry.ceilinged == blocked, "\(action)")
            }
            // An older server doesn't know the job, and would drop a text that names it.
            let copy = try #require(try await Guardrail.query(on: db).filter(\.$policyID != nil).first()?.cedarText)
            #expect(copy.contains("org:update") && !copy.contains("org:readAuditLog"))
        }
    }

    @Test("A condition about the wider permission holds for its jobs too")
    func condition() throws {
        let descriptor = ConditionalPolicyDescriptor(
            id: UUID(), name: "p", effect: .allow, permissions: [.set(.admin, service: nil)], callers: [.user],
            condition: #"action == Action::"org:update""#)
        #expect(!Self.jobs.contains { descriptor.source.text.contains("\"\($0.job)\"") })
        let named = ConditionalPolicyDescriptor(
            id: UUID(), name: "p", effect: .allow, permissions: [.action("org:readAuditLog")], callers: [.user],
            condition: "true")
        #expect(named.source.text.contains("org:readAuditLog"))
    }

    @Test("A read-only API key lists enrollments and reads the audit log for whoever may do so")
    func readOnlyKey() async throws {
        try await withFixture { fixture, person in
            let db = fixture.app.db
            let reads: Set = ["agent:readEnrollments", "org:readAuditLog"]
            for (name, role) in [("olga", IAMRole.admin), ("vera", .viewer)] {
                let user = try await person(name, role)
                let key = try await user.generateAPIKey(on: db, name: "read", restriction: .readOnly)
                #expect(try await fixture.able(key) == (role == .admin ? reads : []))
            }
        }
    }
}
