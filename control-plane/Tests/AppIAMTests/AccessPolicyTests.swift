import AppTestSupport
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// Policies in the decision, and the role bindings that become policies (#2002).
@Suite("Access Policies", .serialized, .postgresFixture)
struct AccessPolicyTests {
    private struct Tree {
        let app: Application
        let home: ProjectFixture
        let folder: OrganizationalUnit
        let vm: VM
        let otherVM: VM
        let person: User
        let group: Group
        let account: ServiceAccount

        var organizationID: UUID { home.organization.id! }
        var organizationNode: IAMNode { IAMNode(type: .organization, id: organizationID) }
        var projectNode: IAMNode { IAMNode(type: .project, id: home.project.id!) }
        var folderNode: IAMNode { IAMNode(type: .organizationalUnit, id: folder.id!) }
        var vmNode: IAMNode { IAMNode(type: .virtualMachine, id: vm.id!) }
        var otherVMNode: IAMNode { IAMNode(type: .virtualMachine, id: otherVM.id!) }
        var personID: IAMPrincipal { .user(person.id!) }
        var groupID: IAMPrincipal { IAMPrincipal(type: .group, id: group.id!) }
        var accountID: IAMPrincipal { .serviceAccount(account.id!) }

        func allows(_ principal: IAMPrincipal, _ action: String, _ node: IAMNode) async throws -> Bool {
            try await decide(principal, action, node).verdict.allowed
        }

        func decide(
            _ principal: IAMPrincipal, _ action: String, _ node: IAMNode
        ) async throws -> IAMDecisionEngine.Decision {
            let target = IAMCheckTarget(principal: principal, node: node)
            let built = try await IAMDecisionEngine.compiledSet(app)
            return try #require(
                try await IAMDecisionEngine.decide([target], action: action, built: built, on: app.db)[target])
        }

        @discardableResult
        func add(
            _ effect: AccessPolicyEffect, _ permissions: [String], who: Set<IAMPrincipal>,
            except: Set<IAMPrincipal> = [], places: Set<IAMNode>, everyone: Bool = false,
            condition: String? = nil, endsAt: Date? = nil, name: String = "p-\(UUID().uuidString)"
        ) async throws -> AccessPolicy {
            let policy = AccessPolicy(
                organizationID: organizationID, name: name, effect: effect, permissions: permissions,
                everyone: everyone, condition: condition, endsAt: endsAt)
            try await policy.create(on: app.db)
            try await AccessPolicyStore.insertNames(
                of: policy, who: who, except: except, places: places, on: app.db)
            return policy
        }

        func rebuild() async throws {
            await app.cedarPolicySet.rebuild(
                version: try await PolicySetVersionService.current(on: app.db), on: app.db)
        }

        func policyCount() async throws -> Int { try await AccessPolicy.query(on: app.db).count() }
    }

    private func withTree(_ test: (Tree) async throws -> Void) async throws {
        try await withProjectApp(prefix: "policies") { app, builder, home in
            let folder = try await builder.createOU(name: "Shop", description: "", organization: home.organization)
            home.project.$organization.id = nil
            home.project.$organizationalUnit.id = try folder.requireID()
            try await home.project.save(on: app.db)
            let person = try await builder.createUser(username: "alice", email: "alice@example.com")
            let group = try await builder.createGroup(
                name: "Night Shift", description: "", organization: home.organization)
            let account = ServiceAccount(name: "deployer", projectID: try home.project.requireID())
            try await account.save(on: app.db)
            try await test(
                Tree(
                    app: app, home: home, folder: folder,
                    vm: try await builder.createVM(name: "web", project: home.project, environment: "production"),
                    otherVM: try await builder.createVM(name: "db", project: home.project),
                    person: person, group: group, account: account))
        }
    }

    // MARK: - Linking

    @Test("Turning role bindings into policies changes nobody's access")
    func linkingKeepsAccess() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let builder = TestDataBuilder(db: db)
            let member = try await builder.createUser(username: "bob", email: "bob@example.com")
            try await UserGroup(userID: member.requireID(), groupID: tree.group.requireID()).save(on: db)

            let customRole = UUID()
            let prepared = try RoleStore.prepare(
                id: customRole, actions: ["vm:read", "vm:restart"], cedarText: nil,
                existingRoles: RoleDescriptor.seededDefaults(), engine: tree.app.cedarEngine)
            _ = try await RoleStore.create(
                id: customRole, name: "restarter", description: nil, ownerType: .organization,
                ownerID: tree.organizationID, prepared: prepared, createdBy: nil, on: db)
            try await tree.rebuild()

            // Rows as a server from before policies writes them.
            func row(_ principal: IAMPrincipal, _ role: UUID, _ node: IAMNode, _ expiresAt: Date? = nil) async throws {
                try await RoleBinding(
                    principalType: principal.type, principalID: principal.id, roleID: role, nodeType: node.type,
                    nodeID: node.id, expiresAt: expiresAt
                ).save(on: db)
            }
            try await row(tree.personID, IAMRole.editor.seededID, tree.projectNode)
            try await row(tree.personID, customRole, tree.vmNode)
            try await row(tree.groupID, IAMRole.viewer.seededID, tree.folderNode, Date().addingTimeInterval(3600))
            try await row(tree.groupID, IAMRole.admin.seededID, tree.folderNode, Date().addingTimeInterval(-3600))
            try await row(tree.accountID, IAMRole.operator.seededID, tree.organizationNode)
            // A deleted role gives nothing before and after.
            try await row(tree.accountID, UUID(), tree.vmNode)

            let principals = [tree.personID, .user(try member.requireID()), tree.accountID]
            let nodes = [tree.organizationNode, tree.folderNode, tree.projectNode, tree.vmNode]
            func access() async throws -> [String: Bool] {
                var answers: [String: Bool] = [:]
                let built = try await IAMDecisionEngine.compiledSet(tree.app)
                let targets = principals.flatMap { p in nodes.map { IAMCheckTarget(principal: p, node: $0) } }
                for action in IAMRoleRegistry.allActions {
                    let types = CedarSchemaBuilder.resourceTypes(for: action)
                    let asked = targets.filter { types.contains($0.node.type.cedarEntityType) }
                    guard !asked.isEmpty else { continue }
                    for (target, decision) in try await IAMDecisionEngine.decide(
                        asked, action: action, built: built, on: db)
                    {
                        answers["\(target.principal) \(action) \(target.node)"] = decision.verdict.allowed
                    }
                }
                return answers
            }

            let before = try await access()
            #expect(before.values.contains(true) && before.values.contains(false))
            let linked = try await PolicyLinker.linkBindings(on: db, logger: tree.app.logger)
            #expect(linked >= 6)
            #expect(try await RoleBinding.query(on: db).filter(\.$policyID == nil).count() == 0)
            #expect(try await access() == before)
            #expect(try await PolicyLinker.linkBindings(on: db, logger: tree.app.logger) == 0)

            let names = Set(try await AccessPolicy.query(on: db).all().map(\.name))
            #expect(names.contains("night-shift-viewer-shop"))
            #expect(names.contains("alice-restarter-web"))
            let ends = try await AccessPolicy.query(on: db).filter(\.$name == "night-shift-viewer-shop").first()
            #expect(ends?.endsAt != nil)
        }
    }

    @Test("Two policies of one name get different ones, and giving a role again changes nothing")
    func names() async throws {
        try await withTree { tree in
            let db = tree.app.db
            func grant(_ user: User, until: Date? = nil) async throws {
                try await RoleBindingService.grant(
                    principalType: .user, principalID: user.requireID(), role: .viewer, nodeType: .virtualMachine,
                    nodeID: tree.vmNode.id, createdBy: nil, expiresAt: until, on: db)
            }
            let twin = try await TestDataBuilder(db: db).createUser(username: "alice.", email: "a2@example.com")
            let before = try await tree.policyCount()
            try await grant(tree.person)
            try await grant(twin)
            try await grant(tree.person)
            #expect(try await tree.policyCount() == before + 2)
            #expect(try await AccessPolicy.query(on: db).filter(\.$name == "alice-viewer-web").count() == 1)
            #expect(try await AccessPolicy.query(on: db).filter(\.$name == "alice-viewer-web-2").count() == 1)

            // The policy and its row end together.
            let end = Date(timeIntervalSince1970: 4_000_000_000)
            try await grant(tree.person, until: end)
            let policy = try #require(
                try await AccessPolicy.query(on: db).filter(\.$name == "alice-viewer-web").first())
            #expect(policy.endsAt == end && policy.revision == 2)
            let row = try await RoleBinding.query(on: db).filter(\.$policyID == policy.requireID()).first()
            #expect(row?.expiresAt == end)
        }
    }

    // MARK: - Allow

    @Test("A policy gives its permissions to everyone it names, in every place it names")
    func allow() async throws {
        try await withTree { tree in
            let member = try await TestDataBuilder(db: tree.app.db).createUser(
                username: "bob", email: "bob@example.com")
            try await UserGroup(userID: member.requireID(), groupID: tree.group.requireID()).save(on: tree.app.db)
            try await tree.add(
                .allow, ["vm:viewer", "vm:restart"], who: [tree.personID, tree.groupID, tree.accountID],
                places: [tree.vmNode, tree.otherVMNode])

            for principal in [tree.personID, .user(try member.requireID()), tree.accountID] {
                for node in [tree.vmNode, tree.otherVMNode] {
                    #expect(try await tree.allows(principal, "vm:read", node))
                    #expect(try await tree.allows(principal, "vm:restart", node))
                    #expect(try await !tree.allows(principal, "vm:delete", node))
                }
                #expect(try await !tree.allows(principal, "project:read", tree.projectNode))
            }
        }
    }

    @Test("An action list is read on a server from before policies as no access, one whole role as the role")
    func olderServers() async throws {
        try await withTree { tree in
            let db = tree.app.db
            func rows(_ permissions: [String], condition: String? = nil) async throws -> [RoleBinding] {
                let policy = try await tree.add(
                    .allow, permissions, who: [tree.personID, tree.accountID], places: [tree.projectNode],
                    condition: condition)
                return try await RoleBinding.query(on: db).filter(\.$policyID == policy.requireID()).all()
            }
            for permissions in [["vm:read"], ["viewer", "vm:restart"], ["vm:editor"]] {
                let rows = try await rows(permissions)
                #expect(rows.count == 2)
                #expect(rows.allSatisfy { $0.roleID == RoleBinding.noRoleID && $0.condition != nil })
            }
            let conditional = try await rows(["editor"], condition: "true")
            #expect(conditional.allSatisfy { $0.roleID == RoleBinding.noRoleID && $0.condition != nil })
            let whole = try await rows(["editor"])
            #expect(whole.allSatisfy { $0.roleID == IAMRole.editor.seededID && $0.condition == nil })
        }
    }

    @Test("A policy that has ended gives nothing and blocks nothing")
    func ended() async throws {
        try await withTree { tree in
            let past = Date().addingTimeInterval(-60)
            try await tree.add(.allow, ["editor"], who: [tree.personID], places: [tree.projectNode], endsAt: past)
            #expect(try await !tree.allows(tree.personID, "vm:read", tree.vmNode))
            try await tree.add(.allow, ["viewer"], who: [tree.personID], places: [tree.projectNode])
            try await tree.add(.block, ["*"], who: [], places: [tree.projectNode], everyone: true, endsAt: past)
            #expect(try await tree.allows(tree.personID, "vm:read", tree.vmNode))
        }
    }

    // MARK: - Block

    @Test("A block wins over any allow, reaches everything below, and spares who it leaves out")
    func block() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let member = try await TestDataBuilder(db: db).createUser(username: "bob", email: "bob@example.com")
            let memberID = IAMPrincipal.user(try member.requireID())
            try await UserGroup(userID: member.requireID(), groupID: tree.group.requireID()).save(on: db)
            try await tree.add(
                .allow, ["admin"], who: [tree.personID, memberID, tree.accountID], places: [tree.organizationNode])

            let everyone = try await tree.add(
                .block, ["vm:delete"], who: [], except: [tree.groupID], places: [tree.folderNode], everyone: true)
            #expect(try await !tree.allows(tree.personID, "vm:delete", tree.vmNode))
            #expect(try await !tree.allows(tree.accountID, "vm:delete", tree.vmNode))
            #expect(try await tree.allows(memberID, "vm:delete", tree.vmNode))
            #expect(try await tree.allows(tree.personID, "vm:read", tree.vmNode))
            try await everyone.delete(on: db)
            #expect(try await tree.allows(tree.personID, "vm:delete", tree.vmNode))

            let group = try await tree.add(.block, ["vm:*"], who: [tree.groupID], places: [tree.vmNode])
            #expect(try await !tree.allows(memberID, "vm:read", tree.vmNode))
            #expect(try await tree.allows(memberID, "vm:read", tree.otherVMNode))
            #expect(try await tree.allows(tree.personID, "vm:read", tree.vmNode))

            // A decision names the policies behind it.
            let denied = try await tree.decide(memberID, "vm:read", tree.vmNode)
            #expect(denied.denyingCeilingIDs == [PolicyDescriptor.policyID(try group.requireID())])
            #expect(denied.verdict.tier == "policy")
        }
    }

    // MARK: - Conditions

    @Test("A condition narrows an allow and a block")
    func conditions() async throws {
        try await withTree { tree in
            let production = "resource has environment && resource.environment == \"production\""
            let allow = try await tree.add(
                .allow, ["vm:read", "vm:delete"], who: [tree.personID], places: [tree.projectNode],
                condition: production)
            // Not compiled yet, so it can't be judged and gives nothing.
            #expect(try await !tree.allows(tree.personID, "vm:read", tree.vmNode))
            try await tree.rebuild()
            #expect(try await tree.allows(tree.personID, "vm:read", tree.vmNode))
            #expect(try await !tree.allows(tree.personID, "vm:read", tree.otherVMNode))
            #expect(try await !tree.allows(tree.accountID, "vm:read", tree.vmNode))
            #expect(try await !tree.allows(tree.personID, "vm:restart", tree.vmNode))
            let decision = try await tree.decide(tree.personID, "vm:read", tree.vmNode)
            #expect(decision.verdict.determiningPolicyIDs == [PolicyDescriptor.policyID(try allow.requireID())])

            try await tree.add(.allow, ["viewer"], who: [tree.accountID], places: [tree.projectNode])
            try await tree.add(
                .block, ["*"], who: [], places: [tree.projectNode], everyone: true, condition: production)
            // Not compiled yet, so it blocks as if its condition held.
            #expect(try await !tree.allows(tree.accountID, "vm:read", tree.otherVMNode))
            try await tree.rebuild()
            #expect(try await tree.allows(tree.accountID, "vm:read", tree.otherVMNode))
            #expect(try await !tree.allows(tree.accountID, "vm:read", tree.vmNode))
            #expect(try await !tree.allows(tree.personID, "vm:read", tree.vmNode))
        }
    }

    @Test("A condition that doesn't compile takes no other policy down with it")
    func brokenCondition() async throws {
        try await withTree { tree in
            try await tree.add(
                .allow, ["vm:read"], who: [tree.personID], places: [tree.projectNode],
                condition: "resource.nothing == 1")
            try await tree.add(
                .block, ["vm:read"], who: [tree.accountID], places: [tree.projectNode],
                condition: "resource.nothing == 1")
            try await tree.add(.allow, ["viewer"], who: [tree.accountID], places: [tree.projectNode])
            try await tree.rebuild()
            #expect(try await !tree.allows(tree.personID, "vm:read", tree.vmNode))
            #expect(try await !tree.allows(tree.accountID, "vm:read", tree.vmNode))
            #expect(try await tree.allows(tree.accountID, "project:read", tree.projectNode))
        }
    }

    @Test("Every permission set can carry a condition")
    func conditionsCompileForEverySet() async throws {
        try await withTree { tree in
            let services = Set(
                IAMRoleRegistry.allActions.compactMap { $0.split(separator: ":").first.map(String.init) })
            for permissions in [["viewer"], ["operator"], ["editor"], ["admin"]] {
                try await tree.add(
                    .allow, permissions, who: [tree.personID, tree.accountID], places: [tree.organizationNode],
                    condition: "context has mfa && context.mfa")
            }
            for service in services {
                try await tree.add(
                    .block, ["\(service):*"], who: [], places: [tree.organizationNode], everyone: true,
                    condition: "resource has environment && resource.environment == \"x\"")
            }
            try await tree.add(
                .block, ["*"], who: [], places: [tree.organizationNode], everyone: true,
                condition: "!(context has mfa)")
            try await tree.rebuild()
            let built = try await IAMDecisionEngine.compiledSet(tree.app)
            #expect(built.conditionalPolicyIDs.count == 4 + services.count + 1)
        }
    }

    // MARK: - Policies that lose a name

    @Test("A policy goes when its last name or place does, and never widens")
    func lostNames() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let base = try await tree.policyCount()
            let bob = try await TestDataBuilder(db: db).createUser(username: "bob", email: "bob@example.com")
            let bobID = IAMPrincipal.user(try bob.requireID())
            let shared = try await tree.add(
                .allow, ["vm:read"], who: [tree.personID, bobID], places: [tree.vmNode, tree.otherVMNode])
            let block = try await tree.add(
                .block, ["vm:delete"], who: [bobID], except: [tree.personID], places: [tree.vmNode, tree.otherVMNode])
            #expect(try await tree.policyCount() == base + 2)

            try await RoleBindingService.revokeAll(
                nodeType: .virtualMachine, nodeID: tree.otherVMNode.id, on: db)
            #expect(try await RoleBinding.query(on: db).filter(\.$policyID == shared.requireID()).count() == 2)
            #expect(try await tree.policyCount() == base + 2)

            // Losing an exception keeps the block.
            try await RoleBindingService.revokeAll(principalType: .user, principalID: tree.personID.id, on: db)
            #expect(try await tree.policyCount() == base + 2)

            try await RoleBindingService.revokeAll(principalType: .user, principalID: bobID.id, on: db)
            #expect(try await AccessPolicy.find(shared.requireID(), on: db) == nil)
            #expect(try await AccessPolicy.find(block.requireID(), on: db) == nil)
            #expect(try await tree.policyCount() == base)
        }
    }

    @Test("Two transactions that each remove one of the last two names leave no empty policy")
    func lastNamesAtOnce() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let bob = try await TestDataBuilder(db: db).createUser(username: "bob", email: "bob@example.com")
            let bobID = IAMPrincipal.user(try bob.requireID())
            let allow = try await tree.add(.allow, ["vm:read"], who: [tree.personID, bobID], places: [tree.vmNode])
            let block = try await tree.add(.block, ["vm:delete"], who: [tree.personID, bobID], places: [tree.vmNode])

            for policy in [try allow.requireID(), try block.requireID()] {
                let (removed, signal) = AsyncStream<Void>.makeStream()
                @Sendable func remove(_ principal: IAMPrincipal, on db: any Database) async throws {
                    try await RoleBinding.query(on: db)
                        .filter(\.$policyID == policy).filter(\.$principalID == principal.id).delete()
                    try await AccessPolicyEntry.query(on: db)
                        .filter(\.$policyID == policy).filter(\.$entityID == principal.id).delete()
                }
                async let first: Void = db.transaction { db in
                    try await remove(tree.personID, on: db)
                    signal.finish()
                    // Long enough for the second to get past its check, if nothing holds it.
                    try await Task.sleep(for: .milliseconds(500))
                }
                async let second: Void = {
                    for await _ in removed {}
                    try await db.transaction { db in try await remove(bobID, on: db) }
                }()
                _ = try await (first, second)
                #expect(try await AccessPolicy.find(policy, on: db) == nil)
            }
        }
    }

    // MARK: - The endpoints that know roles

    @Test("An endpoint for roles refuses to change a policy that says more")
    func roleEndpoints() async throws {
        try await withTree { tree in
            let app = tree.app
            let policy = try await tree.add(
                .allow, ["viewer"], who: [tree.personID, tree.accountID], places: [tree.projectNode],
                name: "readers")
            let member = "/api/projects/\(tree.projectNode.id)/members/\(tree.personID.id)"
            try await app.test(.DELETE, member) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: tree.home.token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("readers"))
            }
            try await app.test(.PATCH, member) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: tree.home.token)
                try req.content.encode(["role": IAMRole.editor.seededID.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            #expect(try await RoleBinding.query(on: app.db).filter(\.$policyID == policy.requireID()).count() == 2)

            // Sign-in sets the role of its provider next to it.
            try await RoleBindingService.setExclusiveGrant(
                principalType: .user, principalID: tree.personID.id, roleID: IAMRole.editor.seededID,
                node: tree.projectNode, createdBy: nil, origin: .signIn, keepingSharedPolicies: true, on: app.db)
            #expect(try await RoleBinding.query(on: app.db).filter(\.$policyID == policy.requireID()).count() == 2)
            #expect(try await tree.allows(tree.personID, "vm:delete", tree.vmNode))
            #expect(try await AccessPolicy.query(on: app.db).filter(\.$origin == .signIn).count() == 1)
        }
    }

    @Test("The members list shows a policy that is no single role")
    func membersList() async throws {
        try await withTree { tree in
            try await tree.add(.allow, ["vm:read"], who: [tree.personID], places: [tree.projectNode])
            try await tree.app.test(.GET, "/api/projects/\(tree.projectNode.id)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: tree.home.token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                #expect(res.body.string.contains(RoleDisplayNames.policyPlaceholder))
            }
        }
    }

    @Test("The last lasting admin counts policies that include admin, and nobody who can't sign in")
    func lastAdmin() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let owner = try tree.home.user.requireID()
            #expect(try await OrganizationAdmins.isLast(owner, of: tree.organizationID, on: db))
            #expect(try await !OrganizationAdmins.isLast(tree.personID.id, of: tree.organizationID, on: db))

            for (permissions, condition, endsAt) in [
                (["admin"], nil, Date().addingTimeInterval(3600)), (["admin"], "context has mfa", nil),
                (["editor", "iam:setPolicy"], nil, nil),
            ] as [([String], String?, Date?)] {
                try await tree.add(
                    .allow, permissions, who: [tree.personID], places: [tree.organizationNode],
                    condition: condition, endsAt: endsAt)
                #expect(try await OrganizationAdmins.isLast(owner, of: tree.organizationID, on: db))
            }

            try await tree.add(
                .allow, ["admin", "vm:exec"], who: [tree.personID, tree.accountID], places: [tree.organizationNode])
            #expect(try await !OrganizationAdmins.isLast(owner, of: tree.organizationID, on: db))
            tree.person.disabledAt = Date()
            try await tree.person.save(on: db)
            #expect(try await OrganizationAdmins.isLast(owner, of: tree.organizationID, on: db))
        }
    }

    // MARK: - Who can

    @Test("Who-can names the policy behind a grant, its condition, and the blocks")
    func whoCan() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let bob = try await TestDataBuilder(db: db).createUser(username: "bob", email: "bob@example.com")
            try await UserGroup(userID: bob.requireID(), groupID: tree.group.requireID()).save(on: db)
            let allow = try await tree.add(
                .allow, ["vm:restart"], who: [tree.personID, tree.groupID], places: [tree.vmNode], name: "restarts")
            let conditional = try await tree.add(
                .allow, ["vm:restart"], who: [tree.accountID], places: [tree.projectNode],
                condition: "resource has environment && resource.environment == \"production\"")
            let block = try await tree.add(
                .block, ["vm:*"], who: [tree.personID], places: [tree.folderNode], name: "not-alice")
            try await tree.rebuild()

            let result = try await WhoCanService.whoCan(
                action: "vm:restart", node: tree.vmNode, app: tree.app, on: db)
            let person = try #require(result.principals.first { $0.principal.id == tree.personID.id })
            #expect(person.policyID == allow.id && person.policyName == "restarts" && person.role == nil)
            let blockID = try block.requireID()
            #expect(person.ceilinged && person.ceilingPolicyIDs == [PolicyDescriptor.policyID(blockID)])
            let viaGroup = try #require(result.principals.first { $0.principal.id == bob.id })
            #expect(viaGroup.via?.id == tree.group.id && viaGroup.policyName == "restarts" && !viaGroup.ceilinged)
            let machine = try #require(result.principals.first { $0.principal.id == tree.accountID.id })
            #expect(machine.conditional && machine.policyID == conditional.id)
            #expect(
                result.ceilings == [
                    WhoCanCeiling(kind: .policy, id: blockID, name: "not-alice", node: tree.folderNode)
                ])
            let delete = try await WhoCanService.whoCan(
                action: "vm:delete", node: tree.vmNode, app: tree.app, on: db)
            #expect(!delete.principals.contains { $0.policyName == "restarts" })

            func groupCan() async throws -> Bool {
                try await WhoCanService.can(
                    principalType: .group, principalID: tree.groupID.id, action: "vm:restart", node: tree.vmNode,
                    app: tree.app, on: db)
            }
            #expect(try await groupCan())
            try await tree.add(
                .block, ["vm:restart"], who: [], except: [tree.groupID], places: [tree.vmNode], everyone: true)
            #expect(try await groupCan())
            try await tree.add(.block, ["vm:restart"], who: [], places: [tree.vmNode], everyone: true)
            #expect(try await !groupCan())
        }
    }

    // MARK: - Transfer

    @Test("A project can't move to another organization while a policy blocks something in it")
    func transfer() async throws {
        try await withTree { tree in
            let db = tree.app.db
            let destination = try await TestDataBuilder(db: db).createOrganization(name: "Elsewhere")
            let destinationID = try destination.requireID()
            // The fixture's own grants on the project, if any, would be refused first.
            try await RoleBinding.query(on: db).filter(\.$nodeID == tree.projectNode.id).delete()
            let ended = try await tree.add(
                .allow, ["viewer"], who: [tree.personID], places: [tree.vmNode],
                endsAt: Date().addingTimeInterval(-60))
            let block = try await tree.add(
                .block, ["vm:delete"], who: [], places: [tree.vmNode], everyone: true, name: "keep-web")
            func move() async throws {
                try await db.transaction { db in
                    let project = try #require(try await Project.find(tree.projectNode.id, on: db))
                    try await ProjectTransferIAM.requireSafeMove(project, to: destinationID, on: db)
                }
            }
            let refused = await #expect(throws: Abort.self) { try await move() }
            #expect(refused?.reason.contains("keep-web") == true)

            try await block.delete(on: db)
            try await move()
            #expect(try await AccessPolicy.find(ended.requireID(), on: db) == nil)
        }
    }
}
