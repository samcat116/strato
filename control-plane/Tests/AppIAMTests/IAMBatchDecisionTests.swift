import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Issue #687: the batch decision entry point.
///
/// Two properties matter, and each has a test here that would fail loudly if
/// it broke:
///
/// 1. **Agreement.** A batched decision must be the decision the per-node path
///    makes — same slice, same verdict, same recorded row. The single-node
///    forms are literally batches of one, so agreement is structural; these
///    tests pin it against real trees anyway, because "structural" is a claim
///    about code that changes.
/// 2. **Cost.** The point of the batch is that authorization stops scaling with
///    list size. `listScopingCostIsFlatInListSize` counts the queries a
///    twenty-five-item batch issues against a one-item batch and requires them
///    to be equal — a regression that reintroduced a per-item read would show
///    up as a number, not as a slow endpoint nobody profiled.
@Suite("IAM Batch Decision Tests", .serialized, .postgresFixture)
final class IAMBatchDecisionTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            app.iamDecisionLogConfig.recordDecisions = true
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    /// A tree with enough shape to exercise every batching seam at once: two
    /// orgs, a nested folder chain, several projects, and resources of more
    /// than one type under them.
    private struct Fixture {
        let org: Organization
        let otherOrg: Organization
        let ou: OrganizationalUnit
        let childOU: OrganizationalUnit
        let folderProject: Project
        let orgProject: Project
        let otherProject: Project
        let vms: [VM]
        let sandbox: Sandbox
        let member: User
        let viaGroup: User
        let outsider: User
        let admin: User
        let nobody: User

        var nodes: [IAMNode] {
            var nodes = vms.map { IAMNode(type: .virtualMachine, id: $0.id!) }
            nodes.append(IAMNode(type: .sandbox, id: sandbox.id!))
            nodes.append(IAMNode(type: .project, id: folderProject.id!))
            nodes.append(IAMNode(type: .project, id: otherProject.id!))
            nodes.append(IAMNode(type: .organizationalUnit, id: childOU.id!))
            nodes.append(IAMNode(type: .organization, id: org.id!))
            nodes.append(IAMNode(type: .user, id: member.id!))
            // A dangling id: nothing behind it, so the chain truncates. The
            // batch must handle it exactly as a lone walk does.
            nodes.append(IAMNode(type: .virtualMachine, id: UUID()))
            return nodes
        }

        var principals: [IAMPrincipal] {
            [member, viaGroup, outsider, admin, nobody].map { .user($0.id!) }
        }
    }

    private func buildFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let org = try await builder.createOrganization(name: "\(prefix) Org")
        let otherOrg = try await builder.createOrganization(name: "\(prefix) Other Org")
        let ou = try await builder.createOU(name: "\(prefix) OU", description: "d", organization: org)
        let childOU = try await builder.createOU(
            name: "\(prefix) Child OU", description: "d", organization: org, parentOU: ou)
        let folderProject = try await builder.createProject(
            name: "\(prefix) Folder Project", description: "d", ou: childOU)
        let orgProject = try await builder.createProject(
            name: "\(prefix) Org Project", description: "d", organization: org)
        let otherProject = try await builder.createProject(
            name: "\(prefix) Other Project", description: "d", organization: otherOrg)

        var vms: [VM] = []
        for (index, project) in [folderProject, orgProject, otherProject].enumerated() {
            vms.append(
                try await builder.createVM(
                    name: "\(prefix)-vm-\(index)", project: project,
                    environment: index == 0 ? "production" : "development"))
        }
        let sandbox = try await builder.createSandbox(name: "\(prefix)-sbx", project: folderProject)

        let member = try await builder.createUser(username: "\(prefix)-member", email: "\(prefix)m@example.com")
        try await builder.addUserToOrganization(user: member, organization: org)
        let viaGroup = try await builder.createUser(username: "\(prefix)-group", email: "\(prefix)g@example.com")
        let group = try await builder.createGroup(name: "\(prefix)-ops", description: "d", organization: org)
        try await UserGroup(userID: viaGroup.id!, groupID: group.id!).save(on: app.db)
        let outsider = try await builder.createUser(username: "\(prefix)-out", email: "\(prefix)o@example.com")
        try await builder.addUserToOrganization(user: outsider, organization: otherOrg)
        let admin = try await builder.createUser(
            username: "\(prefix)-root", email: "\(prefix)r@example.com", isSystemAdmin: true)
        let nobody = try await builder.createUser(username: "\(prefix)-none", email: "\(prefix)n@example.com")

        // Grants at three different heights, so the batch has to get inherited
        // grants right and not just leaf ones.
        try await RoleBindingService.grant(
            principalType: .group, principalID: group.id!, role: .operator,
            nodeType: .organizationalUnit, nodeID: ou.id!, createdBy: nil, on: app.db)
        try await RoleBindingService.grant(
            principalType: .user, principalID: outsider.id!, role: .viewer,
            nodeType: .project, nodeID: folderProject.id!, createdBy: nil, on: app.db)
        try await RoleBindingService.grant(
            principalType: .user, principalID: member.id!, role: .editor,
            nodeType: .virtualMachine, nodeID: vms[0].id!, createdBy: nil, on: app.db)
        // The compiled set decides a condition, so it has to reach the right targets.
        try await savePolicy(
            "conditional", .allow, ["admin"], who: [.user(member.id!)],
            at: [IAMNode(type: .project, id: folderProject.id!)],
            when: "resource has environment && resource.environment == \"production\"", on: app.db)

        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)

        return Fixture(
            org: org, otherOrg: otherOrg, ou: ou, childOU: childOU,
            folderProject: folderProject, orgProject: orgProject, otherProject: otherProject,
            vms: vms, sandbox: sandbox,
            member: member, viaGroup: viaGroup, outsider: outsider, admin: admin, nobody: nobody)
    }

    // MARK: - Agreement

    @Test("Batched ancestor walks and entity slices are identical to the per-node ones")
    func batchedSlicesMatchSingleSlices() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "slice")
            let nodes = fixture.nodes
            let chains = try await IAMResourceTree.resolve(nodes, on: app.db)
            for node in nodes {
                let single = try await IAMResourceTree.resolve(node, on: app.db)
                let fromBatch = chains[node]
                #expect(fromBatch == single, "chain for \(node.type.rawValue) diverged when batched")
            }

            let targets = fixture.principals.flatMap { principal in
                fixture.nodes.map { IAMCheckTarget(principal: principal, node: $0) }
            }

            let batched = try await EntitySliceLoader.load(targets, action: "vm:read", on: app.db)
            // The fixture's condition has to actually reach somebody.
            let conditional = batched.values.contains { $0.allows.contains { $0.policy.condition != nil } }
            #expect(conditional, "fixture no longer exercises conditions")

            for target in targets {
                let single = try await EntitySliceLoader.load(
                    principal: target.principal, node: target.node, action: "vm:read", on: app.db)
                let fromBatch = batched[target]
                #expect(
                    fromBatch == single,
                    "slice for \(target.principal.subject) on \(target.node.type.rawValue) diverged when batched")
            }
        }
    }

    @Test("Batched decisions are identical to the looped single checks across a mixed grid")
    func batchedDecisionsMatchSingleDecisions() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "decide")
            let built = try await IAMDecisionEngine.compiledSet(app)
            let actions = ["vm:read", "vm:start", "vm:delete", "project:read", "org:read", "iam:setPolicy"]

            for action in actions {
                let targets = fixture.principals.flatMap { principal in
                    fixture.nodes.map { IAMCheckTarget(principal: principal, node: $0) }
                }
                let batched = try await IAMDecisionEngine.decide(
                    targets, action: action, built: built, on: app.db)

                for target in targets {
                    let single = try await IAMDecisionEngine.decide(
                        principal: target.principal, action: action, node: target.node,
                        built: built, on: app.db)
                    let fromBatch = batched[target]
                    let agrees = fromBatch?.verdict.allowed == single.verdict.allowed
                    #expect(
                        agrees,
                        "\(action) for \(target.principal.subject) on \(target.node.type.rawValue): batch says \(String(describing: fromBatch?.verdict.allowed)), single says \(single.verdict.allowed)"
                    )
                    let sameCeilings = fromBatch?.denyingBlockIDs == single.denyingBlockIDs
                    #expect(sameCeilings, "ceiling marks diverged for \(action) on \(target.node.type.rawValue)")
                    // Everything else the decision carries into the log row.
                    #expect(
                        fromBatch?.slice.allows == single.slice.allows,
                        "policies diverged for \(action) on \(target.node.type.rawValue)")
                    let sameOrg =
                        fromBatch?.slice.chain.first(where: { $0.type == .organization })?.id
                        == single.slice.chain.first(where: { $0.type == .organization })?.id
                    #expect(sameOrg, "recorded organization diverged for \(action) on \(target.node.type.rawValue)")
                }
            }
        }
    }

    // MARK: - Cost

    @Test("List scoping costs the same number of queries for twenty-five items as for one")
    func listScopingCostIsFlatInListSize() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "flat Org")
            let ou = try await builder.createOU(name: "flat OU", description: "d", organization: org)
            let project = try await builder.createProject(
                name: "flat Project", description: "d", ou: ou)
            let user = try await builder.createUser(username: "flat-user", email: "flat@example.com")
            try await builder.addUserToOrganization(user: user, organization: org)

            var vms: [VM] = []
            for index in 0..<25 {
                vms.append(try await builder.createVM(name: "flat-vm-\(index)", project: project))
            }
            let nodes = vms.map { IAMNode(type: .virtualMachine, id: $0.id!) }

            func queriesToScope(_ nodes: [IAMNode]) async throws -> Int {
                let targets = nodes.map { IAMCheckTarget(principal: .user(user.id!), node: $0) }
                app.fluent.history.start()
                defer { app.fluent.history.stop() }
                _ = try await EntitySliceLoader.load(targets, action: "vm:read", on: app.db)
                return app.fluent.history.queries.count
            }

            let one = try await queriesToScope(Array(nodes.prefix(1)))
            let many = try await queriesToScope(nodes)
            // Equal, not merely sub-linear: every read in the loader is
            // set-based, so list size changes the size of the IN clauses and
            // nothing else. Looping the old single-node path would have made
            // this 25x.
            #expect(many == one, "scoping 25 VMs took \(many) queries, scoping 1 took \(one)")
        }
    }

    @Test("A batch of fifty checks on one resource loads one slice, not fifty")
    func repeatedResourceInABatchLoadsOneSlice() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "repeat")
            let node = IAMNode(type: .virtualMachine, id: fixture.vms[0].id!)
            let principal = IAMPrincipal.user(fixture.member.id!)

            app.fluent.history.start()
            defer { app.fluent.history.stop() }
            let slices = try await EntitySliceLoader.load(
                Array(repeating: IAMCheckTarget(principal: principal, node: node), count: 50),
                action: "vm:read", on: app.db)
            let queries = app.fluent.history.queries.count

            #expect(slices.count == 1)
            // Deduplication happens before any read: fifty identical questions
            // are one question.
            #expect(queries <= 9, "fifty repeats of one check took \(queries) queries")
        }
    }

    // MARK: - Recording

    /// Scope the fixture's VMs for `user` twice in one request and return the rows it logged.
    private func rowsScopingVMs(
        _ fixture: Fixture, for user: User, action: String = "vm:read", method: String, on app: Application
    ) async throws -> [IAMDecisionLog] {
        let nodes = fixture.vms.map { IAMNode(type: .virtualMachine, id: $0.id!) }
        let cache = IAMRequestCache()
        let state = IAMRequestAuthState()
        let context = IAMCheckContext(path: "/api/vms", method: method, requestID: UUID().uuidString)
        func scope() async throws -> [IAMNode: Bool] {
            try await IAMAuthorizer.authorize(
                principal: .user(user.id!), action: action, nodes: nodes,
                context: context, state: state, cache: cache, app: app, db: app.db
            ).mapValues(\.allowed)
        }

        let first = try await scope()
        #expect(first.count == nodes.count)
        #expect(state.decisionEvaluated.withLockedValue { $0 })
        // Every answer is memoized now, so nothing is recorded again.
        let second = try await scope()
        #expect(second == first)

        await app.iamDecisionRecorder.flush()
        return try await IAMDecisionLog.query(on: app.db).filter(\.$requestID == context.requestID).all()
    }

    @Test("Filtering a list for a read records one row per outcome, with the number of items")
    func listRecordsOneRowPerOutcome() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "list")

            let shown = try await rowsScopingVMs(fixture, for: fixture.admin, method: "GET", on: app)
            let all = try #require(shown.first)
            #expect(shown.count == 1)
            #expect(all.decision == "allow")
            #expect(all.itemCount == fixture.vms.count)
            #expect(all.action == "vm:read")
            #expect(all.nodeType == "virtual_machine")
            #expect(all.nodeID == nil)
            #expect(all.determiningPolicies == ["platform-system-admin"])
            // The VMs belong to two organizations, and the row can name only one.
            #expect(all.organizationID == nil)

            let hidden = try await rowsScopingVMs(fixture, for: fixture.nobody, method: "GET", on: app)
            #expect(hidden.map(\.decision) == ["deny"])
            #expect(hidden.map(\.itemCount) == [fixture.vms.count])

            // The outsider reads one of the three VMs, which is alone with its outcome.
            let mixed = try await rowsScopingVMs(fixture, for: fixture.outsider, method: "GET", on: app)
            #expect(mixed.map(\.itemCount).reduce(0, +) == fixture.vms.count)
            let single = mixed.filter { $0.itemCount == 1 }
            #expect(!single.isEmpty)
            #expect(single.allSatisfy { $0.nodeID != nil && $0.organizationID != nil })
        }
    }

    @Test("A batch in a request that can change something records one row per node")
    func mutationRecordsOneRowPerNode() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "record")
            let rows = try await rowsScopingVMs(
                fixture, for: fixture.admin, action: "vm:runCommand", method: "POST", on: app)

            #expect(Set(rows.compactMap(\.nodeID)) == Set(fixture.vms.compactMap(\.id)))
            #expect(rows.allSatisfy { $0.itemCount == 1 && $0.organizationID != nil })
            #expect(Set(rows.compactMap(\.action)) == ["vm:runCommand"])

            // And the whole batch cost one insert pass (#736): the rows ride
            // the shared queue, which hands the drain up to `maxBatchSize` of
            // them as a single multi-row statement.
            let writes = app.iamDecisionRecorder.writeCount.withLockedValue { $0 }
            #expect(writes == 1, "expected one insert for \(rows.count) decisions, got \(writes)")
        }
    }

    @Test("Items that fail to evaluate share one row that keeps one of their errors")
    func evaluationErrorsDoNotSplitAList() {
        func record(_ errors: [String], allowed: Bool = false) -> IAMDecisionRecord {
            IAMDecisionRecord(
                subject: "someone", action: "vm:read", node: IAMNode(type: .virtualMachine, id: UUID()),
                organizationID: nil,
                decision: CedarCheckDecision(allowed: allowed, determiningPolicyIDs: [], evaluationErrors: errors),
                policyVersion: 1, credential: nil,
                context: IAMCheckContext(path: "/api/vms", method: "GET", requestID: nil))
        }
        let errors = ["VM a has no label", "VM b has no label"]
        let entries = IAMDecisionRecord.combined([record([errors[0]]), record([errors[1]]), record([]), record([])])

        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.itemCount == 2 })
        let failed = entries.filter { !$0.decision.evaluationErrors.isEmpty }
        #expect(failed.count == 1)
        #expect(failed.allSatisfy { errors.contains($0.decision.evaluationErrors.joined()) })
    }

    @Test("Two canonical actions on one resource each log their own decision")
    func batchedChecksKeepTheirOwnActions() async throws {
        try await withApp { app in
            let fixture = try await buildFixture(app, prefix: "phrase")
            let token = try await fixture.admin.generateAPIKey(on: app.db)
            let node = IAMNode(type: .virtualMachine, id: fixture.vms[0].id!)
            // `vm:read` and `vm:start` on the same node — what a UI rendering
            // per-resource action buttons sends.
            try await app.test(.POST, "/api/authorization/check") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    AuthorizationController.CheckRequest(checks: [
                        .init(
                            key: "read", action: "vm:read", node: node),
                        .init(
                            key: "start", action: "vm:start", node: node),
                    ]))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            await app.iamDecisionRecorder.flush()
            let rows = try await IAMDecisionLog.query(on: app.db)
                .filter(\.$nodeID == fixture.vms[0].id!)
                .all()
            #expect(Set(rows.compactMap(\.action)) == ["vm:read", "vm:start"])
        }
    }
}
