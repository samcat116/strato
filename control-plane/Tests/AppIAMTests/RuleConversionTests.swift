import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// `convert-rules` (#2011): custom roles, guardrails and custom policies become
/// policies, and nobody's access changes.
@Suite("Converting older rules", .serialized, .postgresFixture)
struct RuleConversionTests {
    /// A project with a production VM and another one, an editor, a second editor who
    /// is in the group `night-shift`, a viewer from outside the organization and a
    /// service account.
    private struct Fixture {
        let app: Application
        let organizationID: UUID
        let projectID: UUID
        let vms: [String: UUID]
        let who: [String: IAMPrincipal]
        let adminToken: String

        func uid(_ name: String) -> String { who[name]!.cedarUID.cedarLiteral }
        var project: String { CedarEntityUID(type: .project, id: projectID).cedarLiteral }
        var projectNode: IAMNode { IAMNode(type: .project, id: projectID) }

        func guardrail(
            _ name: String, _ actions: [String], _ who: GuardrailPrincipalMatch = .any,
            _ what: GuardrailResourceMatch = .any, cedarText: String? = nil, enabled: Bool = true
        ) async throws {
            try await Guardrail(
                name: name, nodeType: .project, nodeID: projectID, actions: actions, principalMatch: who,
                resourceMatch: what, cedarText: cedarText, authored: cedarText != nil, enabled: enabled
            ).create(on: app.db)
        }

        func policy(
            _ name: String, _ effect: IAMPolicyEffect, _ text: String, ofOrganization: Bool = false
        ) async throws {
            let owner = ofOrganization ? (IAMRoleOwnerType.organization, organizationID) : (.project, projectID)
            // Stored as the endpoint would, which refuses new ones.
            let id = UUID()
            let prepared = try await PolicyStore.prepare(
                id: id, cedarText: text, ownerType: owner.0, ownerID: owner.1, engine: app.cedarEngine, on: app.db)
            #expect(prepared.effect == effect)
            try await IAMPolicy(
                id: id, name: name, ownerType: owner.0, ownerID: owner.1, cedarText: text, effect: effect
            ).create(on: app.db)
        }

        @discardableResult
        func role(
            _ name: String, _ actions: [String], extra: String = "", heldBy holders: [String] = []
        ) async throws -> UUID {
            let id = UUID()
            var text = RoleDescriptor.canonicalPermitText(id: id, actions: actions)
            text.removeLast()
            text += "\(extra);"
            try await IAMRoleDefinition(
                id: id, name: name, ownerType: .project, ownerID: projectID, cedarText: text, actions: actions
            ).create(on: app.db)
            for holder in holders {
                _ = try await RoleBindingService.grant(
                    principalType: who[holder]!.type, principalID: who[holder]!.id, roleID: id, nodeType: .project,
                    nodeID: projectID, createdBy: nil, on: app.db)
            }
            return id
        }

        /// Everything that anyone here may do, by the rules as they are stored now.
        func access() async throws -> Set<String> {
            let set = CedarPolicySetCache(engine: app.cedarEngine, logger: app.logger)
            await set.rebuild(version: 0, on: app.db)
            let built = try #require(await set.current)
            #expect(built.skippedGuardrails.isEmpty && built.skippedAuthoredPolicies.isEmpty)
            var allowed: Set<String> = []
            let nodes = [projectNode] + vms.values.map { IAMNode(type: .virtualMachine, id: $0) }
            let targets = who.values.filter { $0.type != .group }.flatMap { principal in
                nodes.map { IAMCheckTarget(principal: principal, node: $0) }
            }
            for action in IAMRoleRegistry.allActions {
                for (target, decision) in try await IAMDecisionEngine.decide(
                    targets, action: action, built: built, on: app.db)
                where decision.verdict.allowed {
                    allowed.insert("\(target.principal.subject) \(action) \(target.node.id)")
                }
            }
            return allowed
        }

        func convert(apply: Bool) async throws -> [String] {
            var input = CommandInput(arguments: ["convert-rules"] + (apply ? ["--apply"] : []))
            let signature = try ConvertRulesCommand.Signature(from: &input)
            let console = CaptureConsole()
            var context = CommandContext(console: console, input: input)
            context.application = app
            try await ConvertRulesCommand().run(using: context, signature: signature)
            return console.lines
        }

        func converted(_ name: String) async throws -> (policy: AccessPolicy, names: AccessPolicyStore.Names) {
            let policy = try #require(
                try await AccessPolicy.query(on: app.db).filter(\.$name == name).first(), "\(name)")
            let id = try policy.requireID()
            return (policy, try #require(try await AccessPolicyStore.names(of: [id], on: app.db)[id]))
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withProjectApp(prefix: "conversion") { app, builder, home in
            let projectID = try home.project.requireID()
            let organizationID = try home.organization.requireID()
            var vms: [String: UUID] = [:]
            for name in ["production", "staging"] {
                let vm = try await builder.createVM(name: name, project: home.project, environment: name)
                vms[name] = try vm.requireID()
            }
            var who: [String: IAMPrincipal] = ["admin": .user(try home.user.requireID())]
            for name in ["editor", "night", "outsider"] {
                let person = try await builder.createUser(username: name, email: "\(name)@example.com")
                if name != "outsider" {
                    try await builder.addUserToOrganization(user: person, organization: home.organization)
                }
                who[name] = .user(try person.requireID())
            }
            let account = ServiceAccount(name: "ci", projectID: projectID)
            try await account.save(on: app.db)
            who["ci"] = .serviceAccount(try account.requireID())
            for (name, role) in [
                ("editor", IAMRole.editor), ("night", .editor), ("outsider", .viewer), ("ci", .editor),
            ] {
                _ = try await RoleBindingService.grant(
                    principalType: who[name]!.type, principalID: who[name]!.id, role: role, nodeType: .project,
                    nodeID: projectID, createdBy: nil, on: app.db)
            }
            let group = App.Group(name: "night-shift", description: "", organizationID: organizationID)
            try await group.save(on: app.db)
            try await UserGroup(userID: who["night"]!.id, groupID: group.requireID()).save(on: app.db)
            who["group"] = IAMPrincipal(type: .group, id: try group.requireID())
            try await test(
                Fixture(
                    app: app, organizationID: organizationID, projectID: projectID, vms: vms, who: who,
                    adminToken: home.token))
        }
    }

    @Test("Guardrails become blocks that stop the same people from doing the same")
    func guardrails() async throws {
        try await withFixture { fixture in
            let open = try await fixture.access()
            try await fixture.guardrail(
                "Production: hands off!", ["vm:delete", "volume:*"], .any, .environment("production"))
            try await fixture.guardrail("night", ["vm:restart"], .group(fixture.who["group"]!.id))
            try await fixture.guardrail("outside", ["*"], .externalToOrganization)
            try await fixture.guardrail(
                "written", ["*"],
                cedarText: """
                    @id("written")
                    forbid (principal is User, action in [Action::"vm:stop", Action::"vm:start"],
                        resource is VM in \(fixture.project))
                    when { resource has environment }
                    unless { principal == \(fixture.uid("editor")) };
                    """)
            let before = try await fixture.access()
            #expect(before.count < open.count)

            let shown = try await fixture.convert(apply: false)
            #expect(shown.contains { $0.contains("becomes the policy 'production-hands-off'") }, "\(shown)")
            #expect(try await Guardrail.query(on: fixture.app.db).filter(\.$policyID == nil).count() == 4)
            #expect(try await AccessPolicy.query(on: fixture.app.db).filter(\.$effect == .block).count() == 0)

            let lines = try await fixture.convert(apply: true)
            #expect(lines.contains("Converted 4 of 4."), "\(lines)")
            #expect(try await fixture.access() == before)

            let (hands, names) = try await fixture.converted("production-hands-off")
            #expect(hands.effect == .block && hands.everyone && hands.permissions == ["vm:delete", "volume:*"])
            #expect(hands.condition == "resource has environment && resource.environment == \"production\"")
            // Every model also has a `description` for debugging, which isn't optional.
            #expect((hands.description as String?) == "Production: hands off!")
            #expect(names.places == [fixture.projectNode])
            #expect(try await fixture.converted("night").names.who == [fixture.who["group"]!])
            // Older servers still compile guardrails, so each block left a copy there.
            let copies = try await Guardrail.query(on: fixture.app.db).all()
            #expect(copies.count == 4 && copies.allSatisfy { $0.policyID != nil })
            #expect(
                try await fixture.convert(apply: true) == ["There are no custom roles, guardrails or custom policies."])
        }
    }

    @Test("Custom policies become policies, unless they allow everyone or every permission")
    func customPolicies() async throws {
        try await withFixture { fixture in
            let project = fixture.project
            try await fixture.policy(
                "outsiders-restart", .permit,
                """
                permit (principal == \(fixture.uid("outsider")), action in [Action::"vm:restart", Action::"vm:read"],
                    resource in \(project))
                when { resource has environment && resource.environment == "staging" };
                """)
            try await fixture.policy(
                "one-vm", .forbid,
                """
                forbid (principal in \(fixture.uid("group")), action == Action::"vm:delete",
                    resource == VM::"\(fixture.vms["staging"]!.uuidString.lowercased())");
                """)
            try await fixture.policy(
                "project-only", .forbid,
                "forbid (principal, action == Action::\"vm:create\", resource == \(project)) unless { principal is User };"
            )
            try await fixture.policy(
                "everybody", .permit,
                "permit (principal is User, action == Action::\"image:read\", resource in \(project));")
            try await fixture.policy(
                "all-of-it", .permit,
                "permit (principal == \(fixture.uid("ci")), action, resource in \(project));")
            try await fixture.policy(
                "ghost", .permit,
                "permit (principal == User::\"\(UUID().uuidString.lowercased())\", action == Action::\"vm:read\", resource in \(project));"
            )
            let before = try await fixture.access()
            let lines = try await fixture.convert(apply: true)
            #expect(lines.contains("Converted 4 of 6."), "\(lines)")
            #expect(lines.contains { $0.contains("BY HAND: It allows everyone") })
            #expect(lines.contains { $0.contains("BY HAND: It allows every permission") })
            #expect(lines.contains { $0.contains("REMOVED: Whoever it names is gone") })
            #expect(try await fixture.access() == before)

            let left = try await IAMPolicy.query(on: fixture.app.db).sort(\.$name).all().map(\.name)
            #expect(left == ["all-of-it", "everybody"])
            #expect(try await fixture.converted("outsiders-restart").policy.permissions == ["vm:read", "vm:restart"])
            let one = try await fixture.converted("one-vm")
            #expect(one.names.who == [fixture.who["group"]!])
            // Whoever may only manage the VM couldn't change the rule, and can't change the policy.
            #expect(one.names.places == [fixture.projectNode])
            #expect(
                one.policy.condition
                    == "resource in VM::\"\(fixture.vms["staging"]!.uuidString.lowercased())\"")
            // Only the project itself, not what is in it.
            #expect(
                try await fixture.converted("project-only").policy.condition?.contains("resource == \(project)") == true
            )
        }
    }

    @Test("What an organization set on a project stays with the organization's admins")
    func organizationRules() async throws {
        try await withFixture { fixture in
            try await fixture.policy(
                "no-deletes", .forbid,
                """
                forbid (principal, action == Action::"vm:delete", resource in \(fixture.project))
                unless { principal == \(fixture.uid("editor")) };
                """, ofOrganization: true)
            try await fixture.policy(
                "outsider-restarts", .permit,
                """
                permit (principal == \(fixture.uid("outsider")), action == Action::"vm:restart",
                    resource in \(fixture.project));
                """, ofOrganization: true)
            let before = try await fixture.access()
            let lines = try await fixture.convert(apply: true)
            #expect(lines.contains("Converted 2 of 2."), "\(lines)")
            #expect(try await fixture.access() == before)

            for name in ["no-deletes", "outsider-restarts"] {
                let (policy, names) = try await fixture.converted(name)
                #expect(names.places == [IAMNode(type: .organization, id: fixture.organizationID)])
                #expect(policy.condition?.contains("resource in \(fixture.project)") == true)
            }
        }
    }

    @Test("A custom role's permissions and conditions go into every policy that uses it")
    func customRoles() async throws {
        try await withFixture { fixture in
            try await fixture.role(
                "restarter", ["vm:restart", "vm:stop"],
                extra: "\nwhen { resource has environment }\nunless { resource.environment == \"production\" }",
                heldBy: ["outsider", "group"])
            try await fixture.role("spare", ["vm:delete"])
            let given = try await fixture.role("from-sign-in", ["vm:delete"], heldBy: ["outsider"])
            let provider = OIDCProvider(
                organizationID: fixture.organizationID, name: "Okta", clientID: "id", clientSecret: "secret")
            provider.defaultRoleID = given
            try await provider.save(on: fixture.app.db)

            let before = try await fixture.access()
            let lines = try await fixture.convert(apply: true)
            #expect(lines.contains("    copied into 2 policies"), "\(lines)")
            #expect(lines.contains("    REMOVED: Nobody has it. It would allow vm:delete"))
            #expect(lines.contains { $0.contains("BY HAND: The sign-in provider 'Okta' gives it") })
            #expect(try await fixture.access() == before)

            let roles = try await IAMRoleDefinition.query(on: fixture.app.db).filter(\.$managed == false).all()
            #expect(roles.map(\.name) == ["from-sign-in"])
            let copies = try await AccessPolicy.query(on: fixture.app.db).filter(\.$condition != nil).all()
            #expect(copies.count == 2 && copies.allSatisfy { $0.customRoleID == nil && $0.revision == 2 })
            #expect(copies.allSatisfy { $0.permissions == ["vm:restart", "vm:stop"] })
            let rows = try await RoleBinding.query(on: fixture.app.db)
                .filter(\.$policyID ~~ copies.compactMap(\.id)).all()
            #expect(rows.count == 2)
            #expect(rows.allSatisfy { $0.roleID == RoleBinding.noRoleID && $0.condition != nil })
        }
    }

    @Test("A role that an invitation or a provider names just before a conversion stays")
    func roleNamedMeanwhile() async throws {
        try await withFixture { fixture in
            let role = try await fixture.role("just-invited", ["vm:read"])
            let conversion = try await fixture.app.db.transaction { db in
                #expect(try await IAMRoleDefinition.keepRow(role, on: db))
                let conversion = Task { try await fixture.convert(apply: true) }
                try await waitForLockWaiters(1, on: db)
                try await OrganizationInvitation(
                    userID: fixture.who["outsider"]!.id, organizationID: fixture.organizationID,
                    invitedBy: fixture.who["admin"]!.id, roleID: role
                ).save(on: db)
                return conversion
            }
            let lines = try await conversion.value
            #expect(lines.contains { $0.contains("BY HAND: An open invitation gives it") }, "\(lines)")
            #expect(try await IAMRoleDefinition.find(role, on: fixture.app.db) != nil)
        }
    }

    @Test("Neither an invitation nor a provider can name a role that a conversion is removing")
    func roleRemovedMeanwhile() async throws {
        try await withFixture { fixture in
            let organization = "/api/organizations/\(fixture.organizationID)"
            let provider: @Sendable (UUID) -> [String: String] = {
                [
                    "name": "Okta", "clientID": "id", "clientSecret": "secret", "defaultRoleID": $0.uuidString,
                    "authorizationEndpoint": "https://id.example.com/authorize",
                    "tokenEndpoint": "https://id.example.com/token", "jwksURI": "https://id.example.com/keys",
                ]
            }
            let saved = OIDCProvider(
                organizationID: fixture.organizationID, name: "Entra", clientID: "id", clientSecret: "secret",
                authorizationEndpoint: "https://id.example.com/authorize",
                tokenEndpoint: "https://id.example.com/token", jwksURI: "https://id.example.com/keys")
            try await saved.save(on: fixture.app.db)
            let requests: [(HTTPMethod, String, @Sendable (UUID) -> [String: String])] = [
                (.POST, "\(organization)/members", { ["userEmail": "outsider@example.com", "role": $0.uuidString] }),
                (.POST, "\(organization)/oidc-providers", provider),
                (.PUT, "\(organization)/oidc-providers/\(try saved.requireID())", { ["defaultRoleID": $0.uuidString] }),
            ]
            for (method, path, body) in requests {
                // The organization's, so that all of them may name it.
                let id = UUID()
                try await IAMRoleDefinition(
                    id: id, name: "going", ownerType: .organization, ownerID: fixture.organizationID,
                    cedarText: RoleDescriptor.canonicalPermitText(id: id, actions: ["vm:read"]), actions: ["vm:read"]
                ).create(on: fixture.app.db)
                let answer = try await fixture.app.db.transaction { db in
                    #expect(try await IAMRoleDefinition.lockRow(id, on: db))
                    let answer = Task {
                        var status: HTTPStatus?
                        try await fixture.app.test(method, path) { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: fixture.adminToken)
                            try req.content.encode(body(id))
                        } afterResponse: {
                            status = $0.status
                        }
                        return status
                    }
                    try await waitForLockWaiters(1, on: db)
                    try await IAMRoleDefinition.query(on: db).filter(\.$id == id).delete()
                    return answer
                }
                let status = try await answer.value
                #expect([.notFound, .conflict].contains(status), "\(method) \(path): \(String(describing: status))")
            }
            #expect(try await OrganizationInvitation.query(on: fixture.app.db).count() == 0)
            #expect(try await OIDCProvider.query(on: fixture.app.db).all().map(\.defaultRoleID) == [nil])
        }
    }

    @Test("A custom role stays as long as another rule asks who has it")
    func rolesThatOthersAskAbout() async throws {
        try await withFixture { fixture in
            let asked = try await fixture.role("on-duty", ["vm:read"])
            let held = try await fixture.role("on-call", ["vm:read"], heldBy: ["night"])
            let field = { (id: UUID) in "context.grants[\"\(RoleDescriptor.grantsUsersField(id))\"]" }
            // Everyone else keeps their hands off. This one becomes a block, the
            // other stays because it allows everyone.
            try await fixture.guardrail(
                "duty-only", [],
                cedarText: """
                    forbid (principal is User, action == Action::"vm:delete", resource in \(fixture.project))
                    unless { principal in \(field(asked)) };
                    """)
            try await fixture.policy(
                "call-reads", .permit,
                """
                permit (principal, action == Action::"vm:read", resource in \(fixture.project))
                when { principal is User && principal in \(field(held)) };
                """)
            let before = try await fixture.access()
            let lines = try await fixture.convert(apply: true)
            for rule in ["duty-only", "call-reads"] {
                #expect(
                    lines.contains { $0.contains("BY HAND: The Cedar text of '\(rule)' asks who has it") }, "\(lines)")
            }
            #expect(try await fixture.access() == before)
            let roles = try await IAMRoleDefinition.query(on: fixture.app.db).filter(\.$managed == false).all()
            #expect(Set(roles.map(\.name)) == ["on-duty", "on-call"])

            // Also when nothing but the block that it became still asks.
            #expect(try await fixture.convert(apply: true).contains { $0.contains("'duty-only' asks who has it") })
        }
    }

    @Test("A rule that is switched off stays, and so does everything when an answer would change")
    func stops() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            try await fixture.guardrail("off", ["vm:delete"], enabled: false)
            try await fixture.guardrail("on", ["vm:delete"])
            #expect(try await fixture.convert(apply: true).contains { $0.contains("BY HAND: It is switched off") })
            #expect(try await Guardrail.query(on: db).filter(\.$policyID == nil).all().map(\.name) == ["off"])

            // The check notices a rule that got lost on the way.
            try await fixture.guardrail("again", ["vm:stop"], .group(fixture.who["group"]!.id))
            let (engine, logger) = (fixture.app.cedarEngine, fixture.app.logger)
            let check = try await RuleConversionCheck(
                items: try await RuleConversion.plan(on: db), engine: engine, logger: logger, on: db)
            #expect(try await check.differences(engine: engine, logger: logger, on: db).isEmpty)
            try await Guardrail.query(on: db).filter(\.$name == "again").delete()
            let differences = try await check.differences(engine: engine, logger: logger, on: db)
            #expect(!differences.isEmpty && differences.allSatisfy { !$0.wasAllowed && $0.action == "vm:stop" })
            #expect(Set(differences.map(\.principal)) == [fixture.who["night"]!])
        }
    }

    @Test("No new custom role, guardrail or custom policy is accepted, and the refusal says what to do")
    func refusesNewOnes() async throws {
        try await withFixture { fixture in
            let place = fixture.projectID.uuidString
            for (path, body) in [
                ("roles", #"{"name":"a","ownerType":"project","ownerId":"\#(place)","actions":["vm:read"]}"#),
                ("guardrails", #"{"name":"a","nodeType":"project","nodeId":"\#(place)","actions":["vm:read"]}"#),
                (
                    "policies",
                    #"{"name":"a","ownerType":"project","ownerId":"\#(place)","cedarText":"forbid (principal, action, resource);"}"#
                ),
            ] {
                try await fixture.app.test(.POST, "/api/iam/\(path)") { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: fixture.adminToken)
                    request.headers.contentType = .json
                    request.body = ByteBuffer(string: body)
                } afterResponse: { response in
                    #expect(response.status == .gone, "\(path): \(response.body.string)")
                    #expect(response.body.string.contains("Add a policy instead"))
                }
            }
        }
    }
}
