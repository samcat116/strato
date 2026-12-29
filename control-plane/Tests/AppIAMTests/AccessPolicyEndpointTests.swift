import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// The policy API (#2002): who may add, change and see a policy, and what saving
/// refuses.
@Suite("Access Policy API", .serialized, .postgresFixture)
struct AccessPolicyEndpointTests {
    private typealias Policy = AccessPolicyController.Policy
    private typealias Preview = AccessPolicyController.Preview

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let otherProject: Project
        let vm: VM
        let otherVM: VM
        let sandbox: Sandbox
        let group: Group
        let organizationAdmin: (user: User, token: String)
        /// Administers `project` and nothing else.
        let projectAdmin: (user: User, token: String)
        /// In the organization, without a role.
        let member: (user: User, token: String)
        let systemToken: String

        func send(
            _ method: HTTPMethod, _ path: String = "", _ body: [String: Any]? = nil, as token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            let token = token ?? organizationAdmin.token
            try await app.test(method, "/api/policies\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func add(_ body: [String: Any], as token: String? = nil) async throws -> Policy {
            let response = try await send(.POST, "", body, as: token)
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(Policy.self)
        }

        func can(_ principal: IAMPrincipal, _ action: String, _ node: IAMNode) async throws -> Bool {
            let target = IAMCheckTarget(principal: principal, node: node)
            let built = try await IAMDecisionEngine.compiledSet(app)
            return try #require(
                try await IAMDecisionEngine.decide([target], action: action, built: built, on: app.db)[target]
            ).verdict.allowed
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            func person(_ name: String, role: String? = "member") async throws -> (user: User, token: String) {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                if let role {
                    try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                }
                return (user, try await user.generateAPIKey(on: app.db))
            }
            let project = try await builder.createProject(name: "Shop", description: "", organization: organization)
            let other = try await builder.createProject(name: "Lab", description: "", organization: organization)
            let projectAdmin = try await person("petra")
            try await RoleBindingService.grant(
                principalType: .user, principalID: projectAdmin.user.requireID(), role: .admin, nodeType: .project,
                nodeID: project.requireID(), createdBy: nil, on: app.db)
            let system = try await builder.createUser(
                username: "system", email: "system@example.com", isSystemAdmin: true)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, project: project, otherProject: other,
                    vm: builder.createVM(name: "web", project: project),
                    otherVM: builder.createVM(name: "db", project: project),
                    sandbox: builder.createSandbox(name: "box", project: project),
                    group: builder.createGroup(name: "Night Shift", description: "", organization: organization),
                    organizationAdmin: person("olga", role: "admin"), projectAdmin: projectAdmin,
                    member: person("mia"), systemToken: system.generateAPIKey(on: app.db)))
        }
    }

    private static func ref(_ type: String, _ id: UUID?) -> [String: Any] { ["type": type, "id": id!.uuidString] }

    // MARK: - What it is for

    @Test("One request gives two VMs, a sandbox and a group the same permissions on a project")
    func oneRequestForMany() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            var machines: [IAMPrincipal] = []
            for vm in [fixture.vm, fixture.otherVM] {
                try await GuestIdentity.register(
                    vmID: vm.requireID(), organizationID: fixture.organization.requireID(), createdBy: nil, on: db)
                machines.append(
                    .workload(
                        try #require(try await GuestIdentity.registration(forVM: vm.requireID(), on: db)).principalID))
            }
            try await WorkloadRegistration(
                spiffeID: "spiffe://strato.local/sandbox/box", kind: .workload,
                organizationID: fixture.organization.requireID(), sandboxID: fixture.sandbox.requireID()
            ).save(on: db)
            machines.append(
                .workload(
                    try #require(
                        try await GuestIdentity.registration(forSandbox: fixture.sandbox.requireID(), on: db)
                    ).principalID))
            try await UserGroup(userID: fixture.member.user.requireID(), groupID: fixture.group.requireID()).save(
                on: db)

            let policy = try await fixture.add([
                "name": "shop-crew", "effect": "allow", "permissions": ["vm:operator", "volume:read"],
                "who": [
                    Self.ref("virtual_machine", fixture.vm.id), Self.ref("virtual_machine", fixture.otherVM.id),
                    Self.ref("sandbox", fixture.sandbox.id), Self.ref("group", fixture.group.id),
                ],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            #expect(policy.who.map(\.name) == ["Night Shift", "box", "db", "web"])
            #expect(policy.who.map(\.type) == [.group, .sandbox, .virtualMachine, .virtualMachine])
            #expect(policy.who.map(\.project) == [nil, "Shop", "Shop", "Shop"])
            #expect(policy.where.map(\.name) == ["Shop"])
            #expect(policy.canChange)

            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            for caller in machines + [.user(try fixture.member.user.requireID())] {
                #expect(try await fixture.can(caller, "vm:restart", vm))
                #expect(try await !fixture.can(caller, "vm:delete", vm))
            }

            // The same ID finds it from every side.
            for query in [
                "where=project/\(fixture.project.id!)", "who=virtual_machine/\(fixture.vm.id!)",
                "who=user/\(fixture.member.user.id!)", "organization=\(fixture.organization.id!)&limit=500",
                "where=virtual_machine/\(fixture.vm.id!)&inherited=true",
            ] {
                let list = try await fixture.send(.GET, "?\(query)")
                let page = try list.content.decode(PagedResponse<Policy>.self)
                #expect(page.items.contains { $0.id == policy.id }, "\(query)")
            }
            let direct = try await fixture.send(.GET, "?where=virtual_machine/\(fixture.vm.id!)")
            #expect(try direct.content.decode(PagedResponse<Policy>.self).total == 0)
        }
    }

    @Test("One VM is shared with someone who sees nothing else in its project")
    func shareOneVM() async throws {
        try await withFixture { fixture in
            _ = try await fixture.add([
                "name": "mia-web", "effect": "allow", "permissions": ["vm:viewer"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("virtual_machine", fixture.vm.id)],
            ])
            var names: [String] = []
            try await fixture.app.test(.GET, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.member.token)
            } afterResponse: { response in
                let body = try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any]
                names = (body?["items"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            }
            #expect(names == ["web"])
            let member = IAMPrincipal.user(try fixture.member.user.requireID())
            let project = IAMNode(type: .project, id: try fixture.project.requireID())
            #expect(try await !fixture.can(member, "project:read", project))
            #expect(
                try await !fixture.can(
                    member, "vm:read", IAMNode(type: .virtualMachine, id: try fixture.otherVM.requireID())))
        }
    }

    @Test("A block on the organization stops a project admin, and an organization admin removes it")
    func blockAndRemove() async throws {
        try await withFixture { fixture in
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            let petra = IAMPrincipal.user(try fixture.projectAdmin.user.requireID())
            #expect(try await fixture.can(petra, "vm:delete", vm))
            let block = try await fixture.add(
                [
                    "name": "freeze", "effect": "block", "permissions": ["*"], "everyone": true,
                    "except": [Self.ref("user", fixture.member.user.id)],
                    "where": [Self.ref("organization", fixture.organization.id)],
                ], as: fixture.systemToken)
            #expect(try await !fixture.can(petra, "vm:delete", vm))

            // It covers the organization's admin too, whom only a system admin helps.
            let refused = try await fixture.send(.DELETE, "/\(block.id)")
            #expect(refused.status == .notFound || refused.status == .forbidden)
            let removed = try await fixture.send(.DELETE, "/\(block.id)", as: fixture.systemToken)
            #expect(removed.status == .noContent)
            #expect(try await fixture.can(petra, "vm:delete", vm))

            // One on the project is the organization admin's to undo.
            let own = try await fixture.add(
                [
                    "name": "mine", "effect": "block", "permissions": ["iam:*", "vm:delete"], "everyone": true,
                    "except": [Self.ref("user", fixture.projectAdmin.user.id)],
                    "where": [Self.ref("project", fixture.project.id)],
                ], as: fixture.projectAdmin.token)
            #expect(own.canChange)
            let shown = try await fixture.send(.GET, "/\(own.id)").content.decode(Policy.self)
            #expect(shown.canChange, "The block takes iam:setPolicy from the organization's admin here")
            let changed = try await fixture.send(
                .PATCH, "/\(own.id)", ["revision": own.revision, "permissions": ["vm:delete"]])
            #expect(changed.status == .ok, "\(changed.body.string)")
            #expect(try await fixture.send(.DELETE, "/\(own.id)").status == .noContent)
            #expect(try await Guardrail.query(on: fixture.app.db).count() == 0)
        }
    }

    // MARK: - Changing

    @Test("An edit changes what it names, keeps the rest and is refused for an outdated copy")
    func edit() async throws {
        try await withFixture { fixture in
            let member = IAMPrincipal.user(try fixture.member.user.requireID())
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            let until = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 86400).rounded())
            let policy = try await fixture.add([
                "name": "mia", "description": "for the release", "effect": "allow", "permissions": ["viewer"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
                "until": ISO8601DateFormatter().string(from: until),
            ])
            #expect(policy.until == until && policy.revision == 1 && !policy.ended)

            let response = try await fixture.send(
                .PATCH, "/\(policy.id)",
                [
                    "revision": 1, "permissions": ["vm:restart", "vm:read"], "until": NSNull(),
                    "where": [
                        Self.ref("virtual_machine", fixture.vm.id), Self.ref("virtual_machine", fixture.otherVM.id),
                    ],
                ])
            try #require(response.status == .ok, "\(response.body.string)")
            let changed = try response.content.decode(Policy.self)
            #expect(changed.revision == 2 && changed.until == nil && changed.description == "for the release")
            #expect(changed.where.map(\.name) == ["db", "web"] && changed.name == "mia")
            #expect(try await fixture.can(member, "vm:restart", vm))
            #expect(try await !fixture.can(member, "volume:read", IAMNode(type: .project, id: fixture.project.id!)))

            let outdated = try await fixture.send(.PATCH, "/\(policy.id)", ["revision": 1, "name": "other"])
            #expect(outdated.status == .conflict)
            #expect(try await fixture.send(.DELETE, "/\(policy.id)?revision=1").status == .conflict)
            let flipped = try await fixture.send(.PATCH, "/\(policy.id)", ["revision": 2, "effect": "block"])
            #expect(flipped.status == .badRequest)

            _ = try await fixture.add([
                "name": "taken", "effect": "allow", "permissions": ["viewer"],
                "who": [Self.ref("group", fixture.group.id)], "where": [Self.ref("project", fixture.project.id)],
            ])
            let renamed = try await fixture.send(.PATCH, "/\(policy.id)", ["revision": 2, "name": "taken"])
            #expect(renamed.status == .conflict && renamed.body.string.contains("already has a policy"))
            // A preview says so too, for a new policy and for a new name of this one.
            for replaces in [[:], ["replaces": policy.id.uuidString]] {
                let body: [String: Any] = [
                    "name": "taken", "effect": "allow", "permissions": ["viewer"],
                    "who": [Self.ref("group", fixture.group.id)], "where": [Self.ref("project", fixture.project.id)],
                ]
                let preview = try await fixture.send(.POST, "/preview", body.merging(replaces) { $1 })
                #expect(preview.status == .conflict && preview.body.string.contains("already has a policy"))
            }

            // Every name replaced at once: the policy itself stays.
            let swapped = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": 2, "who": [Self.ref("group", fixture.group.id)]])
            #expect(try swapped.content.decode(Policy.self).who.map(\.type) == [.group])
            #expect(try await !fixture.can(member, "vm:restart", vm))
        }
    }

    @Test("A role somebody holds can be changed as the policy it is, and sign-in's can't")
    func editRoles() async throws {
        try await withFixture { fixture in
            let list = try await fixture.send(.GET, "?who=user/\(fixture.projectAdmin.user.id!)")
            let policy = try #require(try list.content.decode(PagedResponse<Policy>.self).items.first)
            #expect(policy.permissions == ["admin"])
            let narrowed = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": policy.revision, "permissions": ["editor"]])
            #expect(narrowed.status == .ok, "\(narrowed.body.string)")
            // It is still one role, so older servers and the members list read it.
            let row = try #require(
                try await RoleBinding.query(on: fixture.app.db).filter(\.$policyID == policy.id).first())
            #expect(row.roleID == IAMRole.editor.seededID && row.condition == nil)

        }
    }

    @Test("A policy that sign-in keeps can't be changed, and one that no provider keeps can")
    func signInPolicies() async throws {
        try await withFixture { fixture in
            let app = fixture.app
            let organization = try fixture.organization.requireID()
            let provider = OIDCProvider(
                organizationID: organization, name: "IdP", clientID: "client", clientSecret: "secret",
                groupsClaim: "groups", adminClaimValues: ["admins"])
            try await provider.save(on: app.db)
            #expect(
                try await SignInPolicies.set(
                    roleID: IAMRole.viewer.seededID, for: fixture.member.user.requireID(),
                    organizationID: organization, provider: provider.requireID(), on: app.db))
            let id = try #require(try await AccessPolicy.query(on: app.db).filter(\.$origin == .signIn).first())
                .requireID()
            func shown() async throws -> Policy {
                try await fixture.send(.GET, "/\(id)").content.decode(Policy.self)
            }
            let change: [String: Any] = ["revision": 1, "permissions": ["editor"]]
            #expect(try await !shown().canChange)
            #expect(try await fixture.send(.PATCH, "/\(id)", change).status == .conflict)
            #expect(try await fixture.send(.DELETE, "/\(id)").status == .conflict)

            // The provider stops mapping groups to roles, so nobody else would change it.
            provider.setAdminClaimValuesArray([])
            try await provider.save(on: app.db)
            #expect(try await shown().canChange)
            #expect(try await fixture.send(.PATCH, "/\(id)", change).status == .ok)
            let changed = try await shown()
            #expect(changed.origin == .manual && changed.originRef == nil && changed.permissions == ["editor"])
        }
    }

    @Test("A policy that takes its permissions from a custom role lists them before it gets a condition")
    func conditionOnCustomRole() async throws {
        try await withFixture { fixture in
            let roleID = UUID()
            let prepared = try RoleStore.prepare(
                id: roleID, actions: ["vm:restart"], cedarText: nil,
                existingRoles: RoleDescriptor.seededDefaults(), engine: fixture.app.cedarEngine)
            _ = try await RoleStore.create(
                id: roleID, name: "restarter", description: nil, ownerType: .organization,
                ownerID: fixture.organization.requireID(), prepared: prepared, createdBy: nil, on: fixture.app.db)
            let member = IAMPrincipal.user(try fixture.member.user.requireID())
            try await RoleBindingService.grant(
                principalType: .user, principalID: member.id, roleID: roleID, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: fixture.app.db)
            let policy = try #require(
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$customRoleID == roleID).first())
            var change: [String: Any] = [
                "revision": 1, "when": "resource has environment && resource.environment == \"development\"",
            ]
            let path = "/\(try policy.requireID())"
            #expect(try await fixture.send(.PATCH, path, change).status == .conflict)

            change["permissions"] = ["vm:restart"]
            let listed = try await fixture.send(.PATCH, path, change)
            #expect(listed.status == .ok, "\(listed.body.string)")
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            #expect(try await fixture.can(member, "vm:restart", vm))
        }
    }

    // MARK: - What saving refuses

    @Test("A policy needs permission at every place, and hides the places its reader can't see")
    func everyPlace() async throws {
        try await withFixture { fixture in
            let both: [String: Any] = [
                "name": "both", "effect": "allow", "permissions": ["viewer"],
                "who": [Self.ref("group", fixture.group.id)],
                "where": [Self.ref("project", fixture.project.id), Self.ref("project", fixture.otherProject.id)],
            ]
            #expect(try await fixture.send(.POST, "", both, as: fixture.projectAdmin.token).status == .forbidden)
            #expect(try await fixture.send(.POST, "", both, as: fixture.member.token).status == .forbidden)
            let policy = try await fixture.add(both)
            #expect(policy.where.count == 2 && policy.hiddenPlaces == 0)

            let seen = try await fixture.send(.GET, "/\(policy.id)", as: fixture.projectAdmin.token)
            let partial = try seen.content.decode(Policy.self)
            #expect(partial.where.map(\.name) == ["Shop"] && partial.hiddenPlaces == 1)
            let edit = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": 1, "permissions": ["editor"]], as: fixture.projectAdmin.token)
            #expect(edit.status == .forbidden && edit.body.string.contains("1 place"))
            #expect(
                try await fixture.send(.DELETE, "/\(policy.id)", as: fixture.projectAdmin.token).status == .forbidden)

            #expect(try await fixture.send(.GET, "/\(policy.id)", as: fixture.member.token).status == .notFound)
            #expect(try await fixture.send(.GET, "/\(UUID())", as: fixture.member.token).status == .notFound)
            let list = try await fixture.send(
                .GET, "?organization=\(fixture.organization.id!)", as: fixture.member.token)
            #expect(try list.content.decode(PagedResponse<Policy>.self).total == 0)
            #expect(
                try await fixture.send(
                    .GET, "?where=project/\(fixture.project.id!)", as: fixture.member.token
                ).status == .forbidden)
        }
    }

    @Test(
        "A policy isn't saved in a folder that moves away from its author at the same moment",
        arguments: [IAMNodeType.organizationalUnit, .site, .agent])
    func movedFolder(type: IAMNodeType) async throws {
        try await withFixture { fixture in
            let (app, organizationID) = (fixture.app, try fixture.organization.requireID())
            let home = try await fixture.builder.createOU(
                name: "Home", description: "", organization: fixture.organization)
            let folder = try await fixture.builder.createOU(
                name: "Team", description: "", organization: fixture.organization, parentOU: home)
            let folderID = try folder.requireID()
            let placeID: UUID?
            switch type {
            case .site:
                placeID = try await fixture.builder.createSite(organizationScope: .organizationalUnit(folderID)).id
            case .agent:
                placeID = try await fixture.builder.createAgent(
                    named: "host", organizationScope: .organizationalUnit(folderID)
                ).id
            default: placeID = folderID
            }
            // Mia may set policies in "Team" only because it is inside of "Home".
            try await RoleBindingService.grant(
                principalType: .user, principalID: fixture.member.user.requireID(), role: .admin,
                nodeType: .organizationalUnit, nodeID: home.requireID(), createdBy: nil, on: app.db)

            let saving = try await app.db.transaction { db -> Task<TestingHTTPResponse, any Error> in
                _ = try await FolderTreeService.move(
                    folderID: folderID, organizationID: organizationID, under: nil, on: db)
                let saving = Task {
                    try await fixture.send(
                        .POST, "",
                        [
                            "name": "late", "effect": "allow", "permissions": ["viewer"],
                            "who": [Self.ref("group", fixture.group.id)],
                            "where": [Self.ref(type.rawValue, placeID)],
                        ], as: fixture.member.token)
                }
                let sql = try #require(db as? any SQLDatabase)
                var waiting = 0
                for _ in 0..<400 where waiting == 0 {
                    try await Task.sleep(for: .milliseconds(25))
                    waiting =
                        try await sql.raw(
                            """
                            SELECT count(*)::int AS waiting FROM pg_locks
                            WHERE locktype = 'advisory' AND NOT granted
                              AND classid = \(bind: Int(AdvisoryLockNamespace.folderTree.rawValue))
                              AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
                            """
                        ).first(decodingColumn: "waiting", as: Int.self) ?? 0
                }
                #expect(waiting == 1)
                return saving
            }
            #expect(try await saving.value.status == .conflict)
            #expect(try await AccessPolicy.query(on: app.db).filter(\.$name == "late").count() == 0)
        }
    }

    @Test("Someone who leaves while a policy is saved doesn't get access back", arguments: [true, false])
    func leftMeanwhile(namedBefore: Bool) async throws {
        try await withFixture { fixture in
            let (app, organizationID) = (fixture.app, try fixture.organization.requireID())
            let memberID = try fixture.member.user.requireID()
            // Made again in the task, which can't share it.
            @Sendable func whom() -> [[String: Any]] {
                [Self.ref("group", fixture.group.id), Self.ref("user", memberID)]
            }
            let policy = try await fixture.add([
                "name": "viewers", "effect": "allow", "permissions": ["viewer"],
                "who": namedBefore ? whom() : [whom()[0]], "where": [Self.ref("project", fixture.project.id)],
            ])

            let saving = try await app.db.transaction { db -> Task<TestingHTTPResponse, any Error> in
                try await UserOrganization.query(on: db)
                    .filter(\.$user.$id == memberID).filter(\.$organization.$id == organizationID).delete()
                try await OffboardingSweep.userLeftOrganization(
                    userID: memberID, organizationID: organizationID, on: db)
                let sql = try #require(db as? any SQLDatabase)
                let saving = Task {
                    try await fixture.send(
                        .PATCH, "/\(policy.id)",
                        ["revision": policy.revision].merging(namedBefore ? ["name": "readers"] : ["who": whom()]) {
                            $1
                        })
                }
                var waiting = 0
                for _ in 0..<400 where waiting == 0 {
                    try await Task.sleep(for: .milliseconds(25))
                    waiting =
                        try await sql.raw(
                            """
                            SELECT count(*)::int AS waiting FROM pg_stat_activity
                            WHERE datname = current_database() AND wait_event_type = 'Lock'
                            """
                        ).first(decodingColumn: "waiting", as: Int.self) ?? 0
                }
                #expect(waiting == 1)
                return saving
            }
            let answer = try await saving.value
            #expect(answer.status == .conflict, "\(answer.body.string)")
            #expect(try await RoleBinding.query(on: app.db).filter(\.$principalID == memberID).count() == 0)
            let kept = try await fixture.send(.GET, "/\(policy.id)").content.decode(Policy.self)
            #expect(kept.name == "viewers" && kept.who.map(\.id) == [fixture.group.id])
        }
    }

    @Test("Changing where a policy applies keeps the places its author can't see")
    func hiddenPlacesStay() async throws {
        try await withFixture { fixture in
            // May set policies in both projects, and read them in one.
            for (project, permissions) in [
                (fixture.project, ["admin"]), (fixture.otherProject, ["iam:setPolicy"]),
            ] {
                _ = try await fixture.add([
                    "name": "mia-\(project.name.lowercased())", "effect": "allow", "permissions": permissions,
                    "who": [Self.ref("user", fixture.member.user.id)], "where": [Self.ref("project", project.id)],
                ])
            }
            let both = try await fixture.add([
                "name": "both", "effect": "allow", "permissions": ["viewer"],
                "who": [Self.ref("group", fixture.group.id)],
                "where": [Self.ref("project", fixture.project.id), Self.ref("project", fixture.otherProject.id)],
            ])

            let response = try await fixture.send(
                .PATCH, "/\(both.id)",
                ["revision": 1, "where": [Self.ref("virtual_machine", fixture.vm.id)]], as: fixture.member.token)
            try #require(response.status == .ok, "\(response.body.string)")
            let seen = try response.content.decode(Policy.self)
            #expect(seen.where.map(\.id) == [fixture.vm.id] && seen.hiddenPlaces == 1)

            let all = try await fixture.send(.GET, "/\(both.id)").content.decode(Policy.self)
            #expect(Set(all.where.map(\.id)) == [fixture.vm.id, fixture.otherProject.id])
        }
    }

    @Test("Requests that would mean nothing, or something else, are refused")
    func refusals() async throws {
        try await withFixture { fixture in
            let person = Self.ref("user", fixture.member.user.id)
            let project = Self.ref("project", fixture.project.id)
            let base: [String: Any] = [
                "name": "p", "effect": "allow", "permissions": ["viewer"], "who": [person], "where": [project],
            ]
            func status(_ changes: [String: Any?], path: String = "") async throws -> HTTPStatus {
                var body = base
                for (key, value) in changes { body[key] = value }
                return try await fixture.send(.POST, path, body).status
            }
            let network = try await fixture.builder.createProject(
                name: "x", description: "", organization: fixture.organization)
            let elsewhere = try await fixture.builder.createOrganization(name: "Elsewhere")
            try await fixture.builder.addUserToOrganization(
                user: fixture.organizationAdmin.user, organization: elsewhere, role: "admin")

            let bad: [[String: Any?]] = [
                ["name": "Has Spaces"], ["name": "-x"], ["name": UUID().uuidString.lowercased()],
                ["name": String(repeating: "a", count: 64)],
                ["permissions": [String]()], ["permissions": ["vm:nothing"]], ["permissions": ["*"]],
                ["permissions": ["vm:*"]], ["permissions": ["vm:admin"]], ["permissions": ["nope:editor"]],
                ["permissions": ["platform:manageRules"]], ["permissions": ["user:read"]],
                ["permissions": ["vm:list"]], ["effect": "block", "permissions": ["nope:*"]],
                ["effect": "block", "permissions": ["platform:*"]],
                ["who": [Any]()], ["who": nil], ["everyone": true, "who": nil], ["except": [person]],
                ["effect": "block", "everyone": true], ["where": [Any]()],
                ["where": [Self.ref("user", fixture.member.user.id)]], ["where": [Self.ref("platform", UUID())]],
                ["who": [Self.ref("user", UUID())]], ["who": [Self.ref("virtual_machine", UUID())]],
                ["until": "2020-01-01T00:00:00Z"],
                // Means nothing on a VM.
                ["permissions": ["project:delete"], "where": [Self.ref("virtual_machine", fixture.vm.id)]],
                ["where": [project, Self.ref("organization", elsewhere.id)]],
                ["when": "resource.nothing == 1"], ["when": "("],
                ["when": "true }; permit (principal, action, resource) when { true"],
            ]
            for changes in bad {
                #expect(try await status(changes) == .badRequest, "\(changes)")
                #expect(try await status(changes, path: "/preview") == .badRequest, "\(changes)")
            }
            #expect(try await status(["where": [Self.ref("project", UUID())]]) == .forbidden)
            #expect(try await status(["where": [Self.ref("project", network.id)]]) == .created)
            #expect(try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "p").count() == 1)
        }
    }

    @Test("Only a system admin allows what reaches past a project")
    func administratorOnly() async throws {
        try await withFixture { fixture in
            let body: [String: Any] = [
                "name": "announce", "effect": "allow", "permissions": ["network:announce"],
                "who": [Self.ref("group", fixture.group.id)], "where": [Self.ref("project", fixture.project.id)],
            ]
            #expect(try await fixture.send(.POST, "", body).status == .forbidden)
            let policy = try await fixture.add(body, as: fixture.systemToken)
            // Others can still rename it or take someone out, but not widen it.
            #expect(try await fixture.send(.PATCH, "/\(policy.id)", ["revision": 1, "name": "nets"]).status == .ok)
            let wider = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": 2, "who": [Self.ref("user", fixture.member.user.id)]])
            #expect(wider.status == .forbidden)
        }
    }

    @Test("Naming an outsider takes the right to, and is written to the audit log")
    func outsiders() async throws {
        try await withFixture { fixture in
            let outsider = try await fixture.builder.createUser(username: "otto", email: "otto@example.org")
            func body(_ name: String, _ who: UUID?) -> [String: Any] {
                [
                    "name": name, "effect": "allow", "permissions": ["vm:viewer"], "who": [Self.ref("user", who)],
                    "where": [Self.ref("project", fixture.project.id)],
                ]
            }
            _ = try await fixture.add([
                "name": "no-outsiders", "effect": "block", "permissions": ["iam:grantExternal"],
                "who": [Self.ref("user", fixture.projectAdmin.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            // The answer doesn't tell whether there is such a person.
            for id in [outsider.id, UUID()] {
                let refused = try await fixture.send(.POST, "", body("otto", id), as: fixture.projectAdmin.token)
                #expect(refused.status == .forbidden && !refused.body.string.contains("otto"))
            }
            let policy = try await fixture.add(body("otto", outsider.id))
            // Someone without that right still takes the outsider's access away, and gives them no more.
            let more = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": 1, "permissions": ["vm:editor"]], as: fixture.projectAdmin.token)
            #expect(more.status == .forbidden)
            let gone = try await fixture.send(.DELETE, "/\(policy.id)", as: fixture.projectAdmin.token)
            #expect(gone.status == .noContent, "\(gone.body.string)")
        }
    }

    @Test("An organization keeps one admin who is a person, named, without an end")
    func lastAdministrator() async throws {
        try await withFixture { fixture in
            let list = try await fixture.send(.GET, "?where=organization/\(fixture.organization.id!)")
            let policy = try #require(
                try list.content.decode(PagedResponse<Policy>.self).items.first { $0.permissions == ["admin"] })
            let tomorrow = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400))
            for change: [String: Any] in [
                ["permissions": ["editor"]], ["until": tomorrow], ["when": "true"],
                ["who": [Self.ref("group", fixture.group.id)]],
            ] {
                let refused = try await fixture.send(
                    .PATCH, "/\(policy.id)", change.merging(["revision": policy.revision]) { $1 })
                #expect(refused.status == .conflict, "\(change)")

                let whole: [String: Any] = [
                    "name": policy.name, "effect": "allow", "permissions": ["admin"],
                    "who": [Self.ref("user", fixture.organizationAdmin.user.id)],
                    "where": [Self.ref("organization", fixture.organization.id)],
                ]
                func preview(_ body: [String: Any]) async throws -> HTTPStatus {
                    try await fixture.send(
                        .POST, "/preview", body.merging(["replaces": policy.id.uuidString]) { $1 }
                    ).status
                }
                #expect(try await preview(whole.merging(change) { $1 }) == .conflict, "\(change)")
                #expect(try await preview(whole.merging(["description": "why"]) { $1 }) == .ok)
            }
            #expect(try await fixture.send(.DELETE, "/\(policy.id)").status == .conflict)
            #expect(try await AccessPolicy.find(policy.id, on: fixture.app.db)?.revision == policy.revision)

            _ = try await fixture.add([
                "name": "second", "effect": "allow", "permissions": ["vm:exec", "admin"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("organization", fixture.organization.id)],
            ])
            #expect(try await fixture.send(.DELETE, "/\(policy.id)").status == .noContent)
        }
    }

    @Test("A block can't take away its author's right to change it")
    func wayBack() async throws {
        try await withFixture { fixture async throws in
            func body(_ changes: [String: Any]) -> [String: Any] {
                [
                    "name": "b-\(UUID().uuidString.lowercased())", "effect": "block", "permissions": ["iam:*"],
                    "where": [Self.ref("project", fixture.project.id)],
                ].merging(changes) { $1 }
            }
            let petra = Self.ref("user", fixture.projectAdmin.user.id)
            func status(_ changes: [String: Any], as token: String) async throws -> HTTPStatus {
                try await fixture.send(.POST, "/preview", body(changes), as: token).status
            }
            let token = fixture.projectAdmin.token
            #expect(try await status(["everyone": true], as: token) == .conflict)
            #expect(try await status(["who": [petra]], as: token) == .conflict)
            #expect(try await status(["who": [petra], "when": "false"], as: token) == .conflict)
            #expect(try await status(["everyone": true, "except": [petra]], as: token) == .ok)
            #expect(try await status(["who": [Self.ref("user", fixture.member.user.id)]], as: token) == .ok)
            #expect(try await status(["everyone": true, "permissions": ["vm:delete"]], as: token) == .ok)
            // Whoever stands above the place can always undo it.
            #expect(try await status(["everyone": true], as: fixture.organizationAdmin.token) == .ok)
            let both = [Self.ref("project", fixture.project.id), Self.ref("organization", fixture.organization.id)]
            #expect(
                try await status(["everyone": true, "where": both], as: fixture.organizationAdmin.token) == .conflict)
            #expect(try await status(["everyone": true, "where": both], as: fixture.systemToken) == .ok)
        }
    }

    // MARK: - Conditions and older servers

    @Test("A condition decides from the next request on, also when it is changed or removed")
    func condition() async throws {
        try await withFixture { fixture in
            let member = IAMPrincipal.user(try fixture.member.user.requireID())
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            func when(_ environment: String) -> String {
                "resource has environment && resource.environment == \"\(environment)\""
            }
            let policy = try await fixture.add([
                "name": "dev-only", "effect": "allow", "permissions": ["vm:restart"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("project", fixture.project.id)], "when": when("development"),
            ])
            #expect(try await fixture.can(member, "vm:restart", vm))
            func change(_ revision: Int, _ condition: Any) async throws {
                let response = try await fixture.send(
                    .PATCH, "/\(policy.id)", ["revision": revision, "when": condition])
                #expect(response.status == .ok, "\(response.body.string)")
            }
            try await change(1, when("production"))
            #expect(try await !fixture.can(member, "vm:restart", vm))
            try await change(2, NSNull())
            #expect(try await fixture.can(member, "vm:restart", vm))
        }
    }

    @Test("Until a changed condition is compiled, a block blocks and an allow gives nothing")
    func conditionNotCompiledYet() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let petra = IAMPrincipal.user(try fixture.projectAdmin.user.requireID())
            let mia = IAMPrincipal.user(try fixture.member.user.requireID())
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            func when(_ environment: String) -> String {
                "resource has environment && resource.environment == \"\(environment)\""
            }
            let place = [Self.ref("project", fixture.project.id)]
            let block = try await fixture.add([
                "name": "frozen", "effect": "block", "permissions": ["vm:restart"],
                "who": [Self.ref("user", petra.id)], "where": place, "when": when("production"),
            ])
            let allow = try await fixture.add([
                "name": "dev-only", "effect": "allow", "permissions": ["vm:restart"],
                "who": [Self.ref("user", mia.id)], "where": place, "when": when("development"),
            ])
            #expect(try await fixture.can(petra, "vm:restart", vm))
            #expect(try await fixture.can(mia, "vm:restart", vm))

            // Another server saved these, and this one hasn't heard of it.
            func change(_ id: UUID, _ edit: (AccessPolicy) -> Void) async throws {
                let policy = try #require(try await AccessPolicy.find(id, on: db))
                edit(policy)
                try await policy.save(on: db)
            }
            try await change(block.id) { $0.name = "still-frozen" }
            try await change(allow.id) { $0.name = "still-dev-only" }
            #expect(try await fixture.can(petra, "vm:restart", vm))
            #expect(try await fixture.can(mia, "vm:restart", vm))

            try await change(block.id) { $0.permissions = ["vm:restart", "vm:delete"] }
            #expect(try await fixture.can(petra, "vm:restart", vm))
            #expect(try await !fixture.can(petra, "vm:delete", vm))

            try await change(block.id) { $0.condition = when("development") }
            try await change(allow.id) { $0.condition = when("production") }
            #expect(try await !fixture.can(petra, "vm:restart", vm))
            #expect(try await !fixture.can(mia, "vm:restart", vm))
        }
    }

    @Test("What an older server took out of a policy doesn't come back with an edit")
    func pairRevokedByOlderServer() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let (mia, group) = (try fixture.member.user.requireID(), try fixture.group.requireID())
            let policy = try await fixture.add([
                "name": "viewers", "effect": "allow", "permissions": ["viewer"],
                "who": [Self.ref("user", mia), Self.ref("group", group)],
                "where": [Self.ref("project", fixture.project.id), Self.ref("project", fixture.otherProject.id)],
            ])
            try await RoleBinding.query(on: db).filter(\.$policyID == policy.id).filter(\.$principalID == mia)
                .filter(\.$nodeID == fixture.project.requireID()).delete()

            let change: [String: Any] = ["revision": policy.revision, "name": "readers"]
            let refused = try await fixture.send(.PATCH, "/\(policy.id)", change)
            #expect(refused.status == .conflict)
            #expect(refused.body.string.contains("older version of Strato"), "\(refused.body.string)")
            #expect(try await RoleBinding.query(on: db).filter(\.$policyID == policy.id).count() == 3)
            #expect(try await fixture.send(.DELETE, "/\(policy.id)").status == .noContent)
        }
    }

    @Test("An edit doesn't wait for a deletion that is taking names out of the policy", arguments: ["allow", "block"])
    func editDuringDeletion(effect: String) async throws {
        try await withFixture { fixture in
            let policy = try await fixture.add([
                "name": "night", "effect": effect, "permissions": ["vm:restart"],
                "who": [Self.ref("group", fixture.group.id), Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            let (table, column) =
                effect == "allow" ? ("role_bindings", "principal_id") : ("policy_entries", "entity_id")
            let memberID = try fixture.member.user.requireID()
            try await fixture.app.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                // As a deletion does, which has the policy's names before it wants the policy.
                try await sql.raw(
                    "SELECT id FROM \(ident: table) WHERE \(ident: column) = \(bind: memberID) FOR UPDATE"
                ).run()
                let edit = try await fixture.send(
                    .PATCH, "/\(policy.id)", ["revision": policy.revision, "name": "day"])
                #expect(edit.status == .conflict, "\(edit.body.string)")
                #expect(try await fixture.send(.DELETE, "/\(policy.id)").status == .conflict)
                try await sql.raw("DELETE FROM \(ident: table) WHERE \(ident: column) = \(bind: memberID)").run()
            }
            let kept = try await fixture.send(.GET, "/\(policy.id)").content.decode(Policy.self)
            #expect(kept.name == "night" && kept.who.map(\.id) == [fixture.group.id])
        }
    }

    @Test("A server from before policies enforces the same blocks")
    func olderServers() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let account = ServiceAccount(name: "deployer", projectID: try fixture.project.requireID())
            try await account.save(on: db)
            try await RoleBindingService.grant(
                principalType: .serviceAccount, principalID: account.requireID(), role: .editor, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: db)
            try await UserGroup(userID: fixture.projectAdmin.user.requireID(), groupID: fixture.group.requireID())
                .save(on: db)
            let blocks: [[String: Any]] = [
                [
                    "permissions": ["vm:restart"], "who": [Self.ref("group", fixture.group.id)],
                    "where": [Self.ref("virtual_machine", fixture.vm.id)],
                ],
                [
                    "permissions": ["vm:delete", "volume:editor"], "everyone": true,
                    "except": [Self.ref("service_account", account.id)],
                    "where": [Self.ref("project", fixture.project.id)],
                ],
                [
                    "permissions": ["sandbox:*"], "who": [Self.ref("service_account", account.id)],
                    "where": [Self.ref("project", fixture.project.id), Self.ref("project", fixture.otherProject.id)],
                ],
                [
                    "permissions": ["vm:stop"], "everyone": true, "where": [Self.ref("project", fixture.project.id)],
                    "when": "resource has environment && resource.environment == \"development\"",
                ],
                [
                    "permissions": ["vm:start"],
                    "who": [
                        Self.ref("service_account", account.id), Self.ref("user", fixture.projectAdmin.user.id),
                    ],
                    "where": [Self.ref("organization", fixture.organization.id)],
                ],
            ]
            for (index, block) in blocks.enumerated() {
                _ = try await fixture.add(block.merging(["name": "b\(index)", "effect": "block"]) { $1 })
            }

            func answers() async throws -> [String: Bool] {
                var answers: [String: Bool] = [:]
                for principal in [
                    IAMPrincipal.serviceAccount(try account.requireID()),
                    .user(try fixture.projectAdmin.user.requireID()),
                    .user(try fixture.organizationAdmin.user.requireID()),
                ] {
                    for vm in [fixture.vm, fixture.otherVM] {
                        for action in ["vm:restart", "vm:delete", "vm:stop", "vm:start", "vm:read"] {
                            let node = IAMNode(type: .virtualMachine, id: try vm.requireID())
                            answers["\(principal.subject) \(action) \(vm.name)"] =
                                try await fixture.can(principal, action, node)
                        }
                    }
                    let box = IAMNode(type: .sandbox, id: try fixture.sandbox.requireID())
                    answers["\(principal.subject) sandbox"] = try await fixture.can(principal, "sandbox:read", box)
                }
                return answers
            }
            let now = try await answers()
            #expect(now.values.filter { !$0 }.count >= 8 && now.values.contains(true))

            // What an older server sees: the guardrails, and no policy that blocks.
            #expect(
                try await GuardrailStore.attached(
                    to: IAMNode(type: .project, id: fixture.project.requireID()), on: db
                ).isEmpty)
            try await Guardrail.query(on: db).set(\.$policyID, to: nil).update()
            try await AccessPolicy.query(on: db).filter(\.$effect == .block).delete()
            try await fixture.app.cedarPolicySet.rebuild(
                version: PolicySetVersionService.current(on: db) + 1, on: db)
            #expect(try await answers() == now)
        }
    }

    @Test("The guardrail endpoints don't touch the copy of a block")
    func copyIsNotAGuardrail() async throws {
        try await withFixture { fixture in
            _ = try await fixture.add([
                "name": "keep", "effect": "block", "permissions": ["vm:delete"], "everyone": true,
                "where": [Self.ref("project", fixture.project.id)],
            ])
            let copy = try #require(try await Guardrail.query(on: fixture.app.db).first())
            for method in [HTTPMethod.GET, .PATCH, .DELETE] {
                try await fixture.app.test(method, "/api/iam/guardrails/\(copy.requireID())") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.organizationAdmin.token)
                    try req.content.encode(["enabled": false])
                } afterResponse: { response in
                    #expect(response.status == .notFound)
                }
            }
        }
    }

    // MARK: - Preview

    @Test("A preview says who gets what and which blocks take from it, and saves nothing")
    func preview() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            try await UserGroup(userID: fixture.member.user.requireID(), groupID: fixture.group.requireID()).save(
                on: db)
            let onVM = try await fixture.add([
                "name": "no-restart", "effect": "block", "permissions": ["vm:restart"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("virtual_machine", fixture.vm.id)],
            ])
            _ = try await fixture.add([
                "name": "other-people", "effect": "block", "permissions": ["vm:restart"],
                "who": [Self.ref("user", fixture.projectAdmin.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            _ = try await fixture.add([
                "name": "other-place", "effect": "block", "permissions": ["*"], "everyone": true,
                "where": [Self.ref("project", fixture.otherProject.id)],
            ])
            let count = try await AccessPolicy.query(on: db).count()

            func ask(_ body: [String: Any], as token: String? = nil) async throws -> Preview {
                let response = try await fixture.send(.POST, "/preview", body, as: token)
                try #require(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(Preview.self)
            }
            let allow = try await ask([
                "name": "crew", "effect": "allow", "permissions": ["vm:operator"],
                "who": [Self.ref("group", fixture.group.id), Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            #expect(allow.people == 1 && allow.machines == 0)
            #expect(allow.actions.contains("vm:restart") && !allow.actions.contains("vm:delete"))
            #expect(allow.affected.map(\.id) == [onVM.id] && allow.affected.first?.actions == ["vm:restart"])

            // A guardrail counts wherever it meets the places, also below them.
            for (name, project) in [("shop-stays-up", fixture.project), ("elsewhere", fixture.otherProject)] {
                _ = try await GuardrailStore.create(
                    name: name, description: nil, effect: nil,
                    node: IAMNode(type: .project, id: project.requireID()), actions: ["vm:stop"],
                    principalMatch: .any, resourceMatch: .any, createdBy: nil, on: db)
            }
            let stopping = try await ask([
                "name": "crew", "effect": "allow", "permissions": ["vm:stop"],
                "who": [Self.ref("group", fixture.group.id)],
                "where": [Self.ref("organization", fixture.organization.id)],
            ])
            #expect(Set(stopping.affected.map(\.name)) == ["elsewhere", "other-place", "shop-stays-up"])

            let block: [String: Any] = [
                "name": "none", "effect": "block", "permissions": ["vm:delete"], "everyone": true,
                "where": [Self.ref("project", fixture.project.id)],
            ]
            let everyone = try await ask(block)
            #expect(everyone.people == nil)
            #expect(
                Set(everyone.affected.map(\.name)) == ["olga-admin-acme", "petra-admin-shop"], "\(everyone.affected)")
            // What reaches their own project from above is a project admin's to read.
            let partial = try await ask(block, as: fixture.projectAdmin.token)
            #expect(partial.affected.count == 2 && partial.hiddenAffected == 0)
            #expect(try await AccessPolicy.query(on: db).count() == count)

            // Setting policies doesn't include reading them.
            _ = try await fixture.add([
                "name": "sets-only", "effect": "allow", "permissions": ["iam:setPolicy"],
                "who": [Self.ref("user", fixture.member.user.id)],
                "where": [Self.ref("project", fixture.project.id)],
            ])
            let unread = try await ask(
                block.merging(["everyone": false, "who": [Self.ref("user", fixture.projectAdmin.user.id)]]) { $1 },
                as: fixture.member.token)
            #expect(unread.affected.isEmpty && unread.hiddenAffected == 1)
        }
    }

    @Test("A policy stops on its end date with nothing running, and stays listed as ended")
    func ends() async throws {
        try await withFixture { fixture in
            let policy = try await fixture.add([
                "name": "short", "effect": "allow", "permissions": ["vm:restart"],
                "who": [Self.ref("user", fixture.member.user.id)], "where": [Self.ref("project", fixture.project.id)],
                "until": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600)),
            ])
            let member = IAMPrincipal.user(try fixture.member.user.requireID())
            let vm = IAMNode(type: .virtualMachine, id: try fixture.vm.requireID())
            #expect(try await fixture.can(member, "vm:restart", vm))
            let response = try await fixture.send(
                .PATCH, "/\(policy.id)", ["revision": 1, "until": "2026-01-01T00:00:00Z"])
            #expect(try response.content.decode(Policy.self).ended)
            #expect(try await !fixture.can(member, "vm:restart", vm))
        }
    }

    // MARK: - Names

    @Test("Names stand for IDs, and only what the caller may read is found")
    func lookup() async throws {
        try await withFixture { fixture in
            let organization = try fixture.organization.requireID().uuidString
            typealias Found = AccessPolicyController.LookupResponse
            func lookup(_ who: [String], _ places: [String], as token: String? = nil) async throws -> Found {
                let response = try await fixture.send(
                    .POST, "/lookup", ["organizationId": organization, "who": who, "where": places], as: token)
                try #require(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(Found.self)
            }
            func refusal(_ who: [String], _ places: [String], as token: String? = nil) async throws -> String {
                let response = try await fixture.send(
                    .POST, "/lookup", ["organizationId": organization, "who": who, "where": places], as: token)
                #expect(response.status == .badRequest)
                struct Refusal: Decodable { let reason: String }
                return try response.content.decode(Refusal.self).reason
            }

            let found = try await lookup(
                ["vm/web", "vm/Shop/db", "sandbox/box", "group/Night Shift", "user/mia@example.com", "user/petra"],
                ["project/Shop", "vm/Shop/web", "organization/Acme"])
            #expect(
                try found.who.map(\.id) == [
                    fixture.vm.requireID(), fixture.otherVM.requireID(), fixture.sandbox.requireID(),
                    fixture.group.requireID(), fixture.member.user.requireID(), fixture.projectAdmin.user.requireID(),
                ])
            #expect(found.who[0].type == "virtual_machine")
            #expect(found.who[0].project == "Shop")
            #expect(
                try found.where.map(\.id) == [
                    fixture.project.requireID(), fixture.vm.requireID(), fixture.organization.requireID(),
                ])

            // An ID needs no name, and is not looked up.
            let id = UUID()
            #expect(try await lookup(["vm/\(id)"], []).who.map(\.id) == [id])

            // Two VMs of one name: the project in front tells them apart.
            let twin = try await fixture.builder.createVM(name: "web", project: fixture.otherProject)
            let ambiguous = try await refusal([], ["vm/web"])
            #expect(ambiguous.contains(try twin.requireID().uuidString))
            #expect(ambiguous.contains(try fixture.vm.requireID().uuidString))
            #expect(try await lookup([], ["vm/Lab/web"]).where.map(\.id) == [twin.requireID()])
            // Someone who sees only one of them isn't asked to choose.
            #expect(
                try await lookup([], ["vm/web"], as: fixture.projectAdmin.token).where.map(\.id)
                    == [fixture.vm.requireID()])

            // What the caller can't see has the same answer as what doesn't exist.
            let hidden = try await refusal([], ["vm/Lab/web"], as: fixture.projectAdmin.token)
            let missing = try await refusal([], ["vm/Lab/nothing"], as: fixture.projectAdmin.token)
            #expect(hidden == missing.replacingOccurrences(of: "nothing", with: "web"))

            // Outsiders are found only for a caller who may give them access.
            let outsider = try await fixture.builder.createUser(username: "otto", email: "otto@example.org")
            #expect(try await lookup(["user/otto@example.org"], []).who.map(\.id) == [outsider.requireID()])
            #expect(
                try await refusal(["user/otto@example.org"], [], as: fixture.member.token).contains(
                    "You can see no user"))

            // Every problem is in one answer.
            let several = try await refusal(["robot/r2", "group/Nobody"], ["project"])
            #expect(several.contains("robot"))
            #expect(several.contains("Nobody"))
            #expect(several.contains("must be a type and a name or ID"))
        }
    }

    @Test("A folder in front of a name tells two projects apart")
    func lookupInFolders() async throws {
        try await withFixture { fixture in
            let organization = try fixture.organization.requireID()
            let folder = try await fixture.builder.createOU(
                name: "Production", description: "", organization: fixture.organization)
            let project = try await fixture.builder.createProject(name: "Shop", description: "", ou: folder)
            let site = Site(name: "edge", organizationScope: .organizationalUnit(try folder.requireID()))
            try await site.save(on: fixture.app.db)
            let elsewhere = Site(name: "edge", organizationScope: .organization(organization))
            try await elsewhere.save(on: fixture.app.db)
            let response = try await fixture.send(
                .POST, "/lookup",
                [
                    "organizationId": organization.uuidString,
                    "where": ["project/Production/Shop", "folder/Production", "site/Production/edge"],
                ])
            try #require(response.status == .ok, "\(response.body.string)")
            let found = try response.content.decode(AccessPolicyController.LookupResponse.self)
            #expect(try found.where.map(\.id) == [project.requireID(), folder.requireID(), site.requireID()])
        }
    }
}
