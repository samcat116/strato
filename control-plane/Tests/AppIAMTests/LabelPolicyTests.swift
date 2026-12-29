import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// Policies that match on labels (#2010): who carries one, and which resources have
/// one.
@Suite("Policies that match on labels", .serialized, .postgresFixture)
struct LabelPolicyTests {
    private typealias Policy = AccessPolicyController.Policy

    /// Payments and Search each have a group, a person and a VM with their team's
    /// label. Another VM has no label.
    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        /// `payments`, `search` and `bare`.
        let vms: [String: VM]
        let groups: [String: App.Group]
        /// `payments` and `search`, and `admin`, who administers the organization.
        let people: [String: User]
        /// Two machines in Payments: a service account, and the VM that runs in it.
        let machines: [IAMPrincipal]
        let adminToken: String

        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil, as token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? adminToken)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        /// Adds a policy for the project, unless the changes say otherwise.
        @discardableResult
        func add(
            _ name: String, _ effect: String, _ permissions: [String], _ changes: [String: Any]
        ) async throws -> Policy {
            let response = try await send(.POST, "/api/policies", body(name, effect, permissions, changes))
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(Policy.self)
        }

        func body(
            _ name: String, _ effect: String, _ permissions: [String], _ changes: [String: Any]
        ) throws -> [String: Any] {
            [
                "name": name, "effect": effect, "permissions": permissions, "where": [try shop()],
            ].merging(changes) { $1 }
        }

        func shop(_ narrowing: [String: Any] = [:]) throws -> [String: Any] {
            ["type": "project", "id": try project.requireID().uuidString].merging(narrowing) { $1 }
        }

        func refusal(_ body: [String: Any]) async throws -> String {
            let response = try await send(.POST, "/api/policies", body)
            #expect(response.status == .badRequest)
            return response.body.string
        }

        func person(_ name: String) throws -> IAMPrincipal { .user(try people[name]!.requireID()) }
        func node(_ name: String) throws -> IAMNode { IAMNode(type: .virtualMachine, id: try vms[name]!.requireID()) }
        var projectNode: IAMNode { get throws { IAMNode(type: .project, id: try project.requireID()) } }

        /// The VMs where somebody may do something.
        func reach(_ principal: IAMPrincipal, _ action: String = "vm:restart") async throws -> [String] {
            let built = try await IAMDecisionEngine.compiledSet(app)
            var names: [String] = []
            for name in vms.keys.sorted() {
                let target = IAMCheckTarget(principal: principal, node: try node(name))
                let decisions = try await IAMDecisionEngine.decide([target], action: action, built: built, on: app.db)
                if decisions[target]?.verdict.allowed == true { names.append(name) }
            }
            return names
        }

        func canCreate(_ principal: IAMPrincipal, labels: [String: String]?) async throws -> Bool {
            try await IAMDecisionEngine.decide(
                principal: principal, action: "vm:create", node: projectNode,
                built: IAMDecisionEngine.compiledSet(app), newLabels: labels, on: app.db
            ).verdict.allowed
        }

        func whoCan(_ action: String, _ name: String) async throws -> Set<IAMPrincipal> {
            let entries = try await WhoCanService.whoCan(action: action, node: node(name), app: app, on: app.db)
            return Set(entries.principals.map { IAMPrincipal(type: $0.principal.type, id: $0.principal.id) })
        }

        func label(_ vm: String, _ labels: [String: String]) async throws {
            let row = try #require(try await VM.find(vms[vm]!.id, on: app.db))
            row.labels = labels
            try await row.save(on: app.db)
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            let organizationID = try organization.requireID()
            let project = try await builder.createProject(name: "Shop", description: "", organization: organization)
            let projectID = try project.requireID()

            var (vms, groups, people): ([String: VM], [String: App.Group], [String: User]) = ([:], [:], [:])
            for name in ["payments", "search", "bare"] {
                let vm = try await builder.createVM(name: name, project: project)
                if name != "bare" {
                    vm.labels = ["team": name]
                    try await vm.save(on: app.db)
                }
                vms[name] = vm
            }
            for name in ["payments", "search", "admin"] {
                let person = try await builder.createUser(username: name, email: "\(name)@example.com")
                people[name] = person
                try await builder.addUserToOrganization(
                    user: person, organization: organization, role: name == "admin" ? "admin" : "member")
                guard name != "admin" else { continue }
                let group = App.Group(name: name, description: "", organizationID: organizationID)
                group.labels = ["team": name]
                try await group.save(on: app.db)
                try await UserGroup(userID: person.requireID(), groupID: group.requireID()).save(on: app.db)
                groups[name] = group
            }

            let account = ServiceAccount(name: "ci", description: "", projectID: projectID)
            try await account.save(on: app.db)
            let runnerID = try vms["bare"]!.requireID()
            try await GuestIdentity.register(
                vmID: runnerID, organizationID: organizationID, createdBy: nil, on: app.db)
            let runner = try #require(try await GuestIdentity.registration(forVM: runnerID, on: app.db))
            let machines: [IAMPrincipal] = [
                IAMPrincipal(type: .serviceAccount, id: try account.requireID()), .workload(try runner.principalID),
            ]
            for machine in machines {
                try await #require(GroupMachine(machine, groupID: groups["payments"]!.requireID())).save(on: app.db)
            }
            try await test(
                Fixture(
                    app: app, organization: organization, project: project, vms: vms, groups: groups, people: people,
                    machines: machines, adminToken: people["admin"]!.generateAPIKey(on: app.db)))
        }
    }

    private static let payments: [String: String] = ["type": "label", "key": "team", "value": "payments"]
    private static let anyTeam: [String: String] = ["type": "label", "key": "team"]

    // MARK: - Allows

    @Test("What is read about blocks for one caller isn't taken for the next")
    func blocksOfEachCaller() async throws {
        try await withFixture { fixture in
            try await fixture.add("restart", "allow", ["vm:restart"], ["who": [Self.anyTeam]])
            try await fixture.add("payments-only", "block", ["vm:restart"], ["who": [Self.payments]])
            try await fixture.add(
                "not-search", "block", ["vm:restart"],
                ["everyone": true, "except": [["type": "label", "key": "team", "value": "search"], Self.payments]])
            let built = try await IAMDecisionEngine.compiledSet(fixture.app)
            let node = try fixture.node("bare")
            let targets = try ["search", "payments", "admin"].map {
                IAMCheckTarget(principal: try fixture.person($0), node: node)
            }
            func allowed(_ asked: [IAMCheckTarget], _ cache: IAMRequestCache?) async throws -> [Bool?] {
                let decisions = try await IAMDecisionEngine.decide(
                    asked, action: "vm:restart", built: built, cache: cache, on: fixture.app.db)
                return asked.map { decisions[$0]?.verdict.allowed }
            }
            #expect(try await allowed(targets, nil) == [true, false, false], "Together")
            for order in [targets, targets.reversed()] {
                let cache = IAMRequestCache()
                for target in order {
                    #expect(try await allowed([target], cache) == [target == targets[0]], "One after the other")
                }
            }
        }
    }

    @Test("One policy lets each team, its people and its machines, use what has the same label")
    func sameLabel() async throws {
        try await withFixture { fixture in
            let policy = try await fixture.add(
                "teams", "allow", ["vm:operator"],
                ["who": [Self.anyTeam], "where": [fixture.shop(["sameLabels": ["team"]])]])
            #expect(policy.who.map(\.name) == ["team"] && policy.who.map(\.key) == ["team"])
            #expect(policy.where.map(\.sameLabels) == [["team"]])

            let callers = [try fixture.person("payments")] + fixture.machines
            for caller in callers { #expect(try await fixture.reach(caller) == ["payments"]) }
            #expect(try await fixture.reach(fixture.person("search")) == ["search"])

            // Whoever carries it is listed, and nobody else.
            let group = IAMPrincipal(type: .group, id: try fixture.groups["payments"]!.requireID())
            #expect(
                try await fixture.whoCan("vm:restart", "payments").subtracting([fixture.person("admin")])
                    == Set(callers + [group]))
            #expect(try await fixture.whoCan("vm:restart", "bare").isDisjoint(with: callers + [group]))

            // A changed label counts for the next request, on either side.
            try await fixture.label("bare", ["team": "payments"])
            #expect(try await fixture.reach(callers[0]) == ["bare", "payments"])
            let row = try #require(fixture.groups["payments"])
            row.labels = ["team": "search"]
            try await row.save(on: fixture.app.db)
            for caller in callers { #expect(try await fixture.reach(caller) == ["search"]) }
            // Two groups can give two values of one key.
            try await UserGroup(
                userID: fixture.people["search"]!.requireID(), groupID: row.requireID()
            ).save(on: fixture.app.db)
            row.labels = ["team": "payments"]
            try await row.save(on: fixture.app.db)
            #expect(try await fixture.reach(fixture.person("search")) == ["bare", "payments", "search"])
        }
    }

    @Test("Any line of who is enough, and so is any mention of a place, whose labels must all be there")
    func lines() async throws {
        try await withFixture { fixture in
            try await fixture.label("bare", ["team": "payments", "class": "restricted"])
            try await fixture.add(
                "mixed", "allow", ["vm:restart"],
                [
                    "who": [Self.payments, ["type": "user", "id": fixture.people["search"]!.id!.uuidString]],
                    "where": [
                        fixture.shop(["labels": [["key": "team", "value": "payments"], ["key": "class"]]]),
                        fixture.shop(["labels": [["key": "team", "value": "search"]]]),
                    ],
                ])
            for name in ["payments", "search"] {
                #expect(try await fixture.reach(fixture.person(name)) == ["bare", "search"], "\(name)")
            }
        }
    }

    @Test("Lists hold what a label reaches, and policies are listed where they can apply")
    func lists() async throws {
        try await withFixture { fixture in
            let policy = try await fixture.add(
                "teams", "allow", ["vm:viewer"],
                ["who": [Self.payments], "where": [fixture.shop(["labels": [["key": "team", "value": "payments"]]])]])
            struct Listed: Decodable { let name: String }
            let token = try await fixture.people["payments"]!.generateAPIKey(on: fixture.app.db)
            let list = try await fixture.send(.GET, "/api/vms", as: token)
            #expect(list.status == .ok && list.body.string.contains("\"payments\""))
            #expect(!list.body.string.contains("\"bare\"") && !list.body.string.contains("\"name\":\"search\""))

            func isListed(_ query: String) async throws -> Bool {
                try await fixture.send(.GET, "/api/policies?\(query)").content.decode(PagedResponse<Policy>.self)
                    .items.contains { $0.id == policy.id }
            }
            let ids = try fixture.vms.mapValues { try $0.requireID() }
            #expect(try await isListed("inherited=true&where=virtual_machine/\(ids["payments"]!)"))
            #expect(try await !isListed("inherited=true&where=virtual_machine/\(ids["search"]!)"))
            #expect(try await isListed("where=project/\(fixture.project.id!)"))

            // Somebody may be in the same team as a VM that has one, and nobody as one without.
            let place = try fixture.projectNode
            let same = PolicyNarrowing(places: [place: [PlaceLabels(same: ["team"])]])
            #expect(same.canApply(at: place, to: ["team": "search"]) && !same.canApply(at: place, to: ["env": "prod"]))
            let block = PolicyNarrowing(places: same.places, unlabeled: .block)
            #expect(block.canApply(at: place, to: [:]))

            #expect(try await isListed("who=user/\(fixture.people["payments"]!.id!)"))
            #expect(try await isListed("who=virtual_machine/\(ids["bare"]!)"))
            #expect(try await !isListed("who=user/\(fixture.people["search"]!.id!)"))
        }
    }

    @Test("Neither a VM's own label nor a group of another organization makes a who")
    func otherLabels() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let other = Organization(name: "Other", description: "")
            try await other.save(on: db)
            let group = App.Group(name: "Payments", description: "", organizationID: try other.requireID())
            group.labels = ["team": "payments"]
            try await group.save(on: db)
            try await UserGroup(userID: fixture.people["search"]!.requireID(), groupID: group.requireID()).save(on: db)
            // The machine leaves the group, and its VM has the label itself.
            try await GroupMachine.query(on: db).delete()
            try await fixture.label("bare", ["team": "payments"])

            try await fixture.add("payments", "allow", ["vm:restart"], ["who": [Self.payments]])
            for caller in [try fixture.person("search")] + fixture.machines {
                #expect(try await fixture.reach(caller).isEmpty)
            }
            #expect(try await fixture.reach(fixture.person("payments")).count == 3)
        }
    }

    @Test("A policy narrowed by a label never lets anyone create, and a block looks at the labels asked for")
    func creating() async throws {
        try await withFixture { fixture in
            let caller = try fixture.person("payments")
            let team = try fixture.shop(["labels": [["key": "team", "value": "payments"]]])
            try await fixture.add("narrow", "allow", ["vm:editor"], ["who": [Self.payments], "where": [team]])
            #expect(try await fixture.reach(caller, "vm:delete") == ["payments"])
            #expect(try await !fixture.canCreate(caller, labels: ["team": "payments"]))
            #expect(
                try await fixture.refusal(
                    fixture.body("none", "allow", ["vm:create"], ["who": [Self.payments], "where": [team]])
                ).contains("creating"))

            try await fixture.add("create", "allow", ["vm:create"], ["who": [Self.payments]])
            #expect(try await fixture.canCreate(caller, labels: ["team": "search"]))
            try await fixture.add(
                "no-search", "block", ["vm:create"],
                [
                    "who": [Self.payments], "unlabeled": "allow",
                    "where": [fixture.shop(["labels": [["key": "team", "value": "search"]]])],
                ])
            #expect(try await !fixture.canCreate(caller, labels: ["team": "search"]))
            #expect(try await fixture.canCreate(caller, labels: ["team": "payments"]))
            #expect(try await fixture.canCreate(caller, labels: [:]))
            // Asked before the labels are known, such as for a button.
            #expect(try await fixture.canCreate(caller, labels: nil))

            // Nor do the project's own labels say what a group may create in it.
            fixture.project.labels = ["team": "search"]
            try await fixture.project.save(on: fixture.app.db)
            func groupCanCreate() async throws -> Bool {
                try await WhoCanService.can(
                    principalType: .group, principalID: fixture.groups["payments"]!.requireID(),
                    action: "vm:create", node: fixture.projectNode, app: fixture.app, on: fixture.app.db)
            }
            #expect(try await groupCanCreate())
            #expect(try await fixture.canCreate(caller, labels: nil))
            try await fixture.add("frozen", "block", ["vm:create"], ["who": [Self.payments]])
            #expect(try await !groupCanCreate())
        }
    }

    @Test("What a DNS record is created with counts, and not the labels of its zone")
    func creatingRecords() async throws {
        try await withFixture { fixture in
            let caller = try fixture.person("payments")
            let zone = DNSZone(name: "shop.internal", projectID: try fixture.project.requireID())
            try await zone.save(on: fixture.app.db)
            let node = IAMNode(type: .dnsZone, id: try zone.requireID())
            let restricted = try fixture.shop(["labels": [["key": "class", "value": "restricted"]]])

            func canCreate(_ labels: [String: String]?) async throws -> Bool {
                try await IAMDecisionEngine.decide(
                    principal: caller, action: "dns:create", node: node,
                    built: IAMDecisionEngine.compiledSet(fixture.app), newLabels: labels, on: fixture.app.db
                ).verdict.allowed
            }

            try await fixture.add("narrow", "allow", ["dns:editor"], ["who": [Self.payments], "where": [restricted]])
            zone.labels = ["class": "restricted"]
            try await zone.save(on: fixture.app.db)
            #expect(try await !canCreate(["class": "restricted"]))

            try await fixture.add("create", "allow", ["dns:create"], ["who": [Self.payments]])
            try await fixture.add(
                "none", "block", ["dns:create"],
                ["who": [Self.payments], "unlabeled": "allow", "where": [restricted]])
            for labels in [["class": "restricted"], [:]] {
                zone.labels = labels
                try await zone.save(on: fixture.app.db)
                #expect(try await !canCreate(["class": "restricted"]))
                #expect(try await canCreate(["class": "public"]))
                #expect(try await canCreate(nil))
            }
        }
    }

    // MARK: - Blocks

    @Test("A block says what it does with what lacks the label", arguments: ["block", "allow"])
    func unlabeled(_ choice: String) async throws {
        try await withFixture { fixture in
            let caller = try fixture.person("payments")
            try await fixture.add("restart", "allow", ["vm:restart"], ["who": [Self.anyTeam]])
            var block = try fixture.body(
                "others", "block", ["vm:restart"],
                [
                    "everyone": true, "except": [["type": "label", "key": "team", "value": "search"]],
                    "where": [fixture.shop(["labels": [["key": "team", "value": "search"]]])],
                ])
            #expect(try await fixture.refusal(block).contains("unlabeled"))
            block["unlabeled"] = choice
            let saved = try await fixture.send(.POST, "/api/policies", block)
            #expect(saved.status == .created, "\(saved.body.string)")

            #expect(try await fixture.reach(caller) == (choice == "block" ? ["payments"] : ["bare", "payments"]))
            #expect(try await fixture.reach(fixture.person("search")) == ["bare", "payments", "search"])

            // An older server can't look labels up, so its copy blocks all of the place.
            let id = try saved.content.decode(Policy.self).id
            let copy = try #require(try await Guardrail.query(on: fixture.app.db).filter(\.$policyID == id).first())
            #expect(copy.cedarText?.contains("unless") == false)

            // The choice goes with the last label.
            let whole = try await fixture.send(
                .PATCH, "/api/policies/\(id)", ["revision": 1, "where": [fixture.shop()]])
            #expect(whole.status == .ok, "\(whole.body.string)")
            #expect(try whole.content.decode(Policy.self).unlabeled == nil)
            #expect(try await fixture.reach(caller).isEmpty)
        }
    }

    @Test("A block on another team's resources counts for whoever carries no team as the block says")
    func sameLabelBlock() async throws {
        try await withFixture { fixture in
            let admin = try fixture.person("admin")
            #expect(try await fixture.reach(admin).count == 3)
            // Nobody may use what has their own team's label.
            try await fixture.add(
                "own", "block", ["vm:restart"],
                ["everyone": true, "unlabeled": "allow", "where": [fixture.shop(["sameLabels": ["team"]])]])
            #expect(try await fixture.reach(admin).count == 3)
            try await fixture.add("restart", "allow", ["vm:restart"], ["who": [Self.anyTeam]])
            #expect(try await fixture.reach(fixture.person("payments")) == ["bare", "search"])
        }
    }

    @Test("A block doesn't look at the labels of another organization's group, also when the group is asked about")
    func sameLabelBlockForAnotherOrganization() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let other = Organization(name: "Other", description: "")
            try await other.save(on: db)
            let group = App.Group(name: "Partners", description: "", organizationID: try other.requireID())
            group.labels = ["team": "payments"]
            try await group.save(on: db)
            let partner = try await TestDataBuilder(db: db).createUser(username: "partner", email: "p@example.com")
            try await UserGroup(userID: partner.requireID(), groupID: group.requireID()).save(on: db)
            try await RoleBinding(
                principalType: .group, principalID: group.requireID(), role: .editor,
                nodeType: .project, nodeID: fixture.project.requireID()
            ).save(on: db)
            func groupReach() async throws -> [String] {
                var names: [String] = []
                for name in fixture.vms.keys.sorted()
                where try await WhoCanService.can(
                    principalType: .group, principalID: group.requireID(), action: "vm:restart",
                    node: fixture.node(name), app: fixture.app, on: db)
                {
                    names.append(name)
                }
                return names
            }
            let caller = IAMPrincipal.user(try partner.requireID())
            #expect(try await fixture.reach(caller).count == 3)
            #expect(try await groupReach().count == 3)

            // Here the group carries no team, so the block covers whatever has one.
            try await fixture.add(
                "own", "block", ["vm:restart"],
                ["everyone": true, "unlabeled": "block", "where": [fixture.shop(["sameLabels": ["team"]])]])
            #expect(try await fixture.reach(caller).isEmpty)
            #expect(try await groupReach().isEmpty)
        }
    }

    // MARK: - Saving

    @Test("Labels that mean nothing or contradict each other are refused")
    func refusals() async throws {
        try await withFixture { fixture in
            let team: [String: Any] = ["key": "team", "value": "payments"]
            for (changes, words) in [
                (["where": [try fixture.shop(["labels": [team]]), try fixture.shop()]], "with labels and without"),
                (
                    ["where": [try fixture.shop(["labels": [team, ["key": "team", "value": "search"]]])]],
                    "two values of 'team'"
                ),
                (["unlabeled": "block"], "Only a block"),
                (["where": [try fixture.shop(["labels": [["key": ""]]])]], "must not be empty"),
                (["who": [["type": "label", "key": ""]]], "must not be empty"),
            ] as [([String: Any], String)] {
                let body = try fixture.body(
                    "x", "allow", ["vm:restart"], ["who": [Self.payments]].merging(changes) { $1 })
                #expect(try await fixture.refusal(body).contains(words), "\(words)")
            }
            let whole = try fixture.body("x", "block", ["vm:restart"], ["who": [Self.payments], "unlabeled": "allow"])
            #expect(try await fixture.refusal(whole).contains("narrowed by a label"))
            let missing = try await fixture.send(
                .POST, "/api/policies", fixture.body("x", "allow", ["vm:restart"], ["who": [["type": "label"]]]))
            #expect(missing.status == .badRequest)
        }
    }

    @Test("An edit keeps the labels that it leaves out, and a preview counts who carries them")
    func editing() async throws {
        try await withFixture { fixture in
            let narrowed = try fixture.shop(["sameLabels": ["team"], "labels": [["key": "class"]]])
            let body = try fixture.body(
                "teams", "allow", ["vm:restart"], ["who": [Self.payments], "where": [narrowed]])
            let preview = try await fixture.send(.POST, "/api/policies/preview", body)
                .content.decode(AccessPolicyController.Preview.self)
            #expect(preview.people == 1 && preview.machines == 2)

            let policy = try await fixture.add(
                "teams", "allow", ["vm:restart"], ["who": [Self.payments], "where": [narrowed]])
            let renamed = try await fixture.send(
                .PATCH, "/api/policies/\(policy.id)", ["revision": 1, "name": "own", "permissions": ["vm:stop"]]
            ).content.decode(Policy.self)
            #expect(renamed.who == policy.who && renamed.where == policy.where)
            #expect(renamed.where.first?.labels == [LabelTerm(key: "class")])
            let broader = try await fixture.send(
                .PATCH, "/api/policies/\(policy.id)", ["revision": 2, "who": [Self.anyTeam]]
            ).content.decode(Policy.self)
            #expect(broader.who.map(\.name) == ["team"] && broader.where == policy.where)
        }
    }

    @Test("A block locks the label keys that narrow a place, at that place")
    func locksKeys() async throws {
        try await withFixture { fixture in
            func locks() async throws -> [String] {
                try await LabelKeyLock.query(on: fixture.app.db).sort(\.$key).all().map(\.key)
            }
            func add(
                _ name: String, _ more: [String: Any], _ effect: String = "block", _ permission: String = "vm:exec"
            ) async throws -> Policy {
                try await fixture.add(name, effect, [permission], more)
            }
            let organization = try IAMNode(type: .organization, id: fixture.organization.requireID())
            let everywhere: [String: Any] = ["type": "organization", "id": organization.id.uuidString]
            let narrowed = everywhere.merging(["labels": [["key": "class"]], "sameLabels": ["team"]]) { $1 }

            // Of who carries a label only the groups count, and nobody below changes those.
            let whole = try await add("carried", ["who": [["type": "label", "key": "tier"]], "where": [everywhere]])
            #expect(whole.lockedLabelKeys == nil)
            // A project can't lock a key.
            let inProject = try fixture.shop(["sameLabels": ["team"]])
            _ = try await add("in-project", ["everyone": true, "unlabeled": "block", "where": [inProject]])
            let who: [String: Any] = ["who": [["type": "user", "id": try fixture.person("search").id.uuidString]]]
            _ = try await add("allows", who.merging(["where": [narrowed]]) { $1 }, "allow", "vm:restart")
            #expect(try await locks().isEmpty)

            let block = try await add(
                "narrowed", ["everyone": true, "unlabeled": "allow", "where": [narrowed]])
            #expect(block.lockedLabelKeys == ["class", "team"])
            #expect(try await locks() == ["class", "team"])

            // What was unlocked since stays so, and an edit locks what it adds.
            try await LabelKeyLock.query(on: fixture.app.db).delete()
            let more = everywhere.merging(["labels": [["key": "class"], ["key": "tier"]]]) { $1 }
            let edited = try await fixture.send(
                .PATCH, "/api/policies/\(block.id)", ["revision": block.revision, "where": [more]])
            #expect(edited.status == .ok, "\(edited.body.string)")
            #expect(try edited.content.decode(Policy.self).lockedLabelKeys == ["tier"])
            #expect(try await locks() == ["tier"])
        }
    }

    @Test("A file names labels, and what is exported applies without a change")
    func files() async throws {
        try await withFixture { fixture in
            let file: [String: Any] = [
                "name": "restricted", "effect": "block", "permissions": ["vm:exec"], "unlabeled": "block",
                "who": ["label/team=payments"], "except": ["label/on-call"],
                "where": [
                    ["place": "project/Shop", "labels": ["class=restricted"], "sameLabels": ["team"]],
                    ["place": "project/Shop", "labels": ["class=secret"]],
                ],
            ]
            func plan(_ files: [Any]) async throws -> PolicyFileSet.Plan {
                let response = try await fixture.send(
                    .POST, "/api/policies/plan",
                    ["organizationId": fixture.organization.id!.uuidString, "set": "infra", "policies": files])
                try #require(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(PolicyFileSet.Plan.self)
            }
            let first = try await plan([file])
            #expect(first.changes.map(\.name) == ["restricted"])
            // A label can be called `same team`, which isn't the same `team`.
            var lookalike = file
            lookalike["where"] = [
                ["place": "project/Shop", "labels": ["class=restricted", "same team"]],
                ["place": "project/Shop", "labels": ["class=secret"]],
            ]
            let alike = try await plan([lookalike])
            #expect(alike.fingerprint != first.fingerprint)
            #expect(alike.changes[0].fields.map(\.after) != first.changes[0].fields.map(\.after))
            let applied = try await fixture.send(
                .POST, "/api/policies/apply",
                [
                    "organizationId": fixture.organization.id!.uuidString, "set": "infra", "policies": [file],
                    "fingerprint": first.fingerprint,
                ])
            #expect(applied.status == .ok, "\(applied.body.string)")

            let export = try await fixture.send(
                .GET, "/api/policies/export?organization=\(fixture.organization.id!)&set=infra")
            let policies = try #require(
                try (JSONSerialization.jsonObject(with: Data(export.body.string.utf8)) as? [String: Any])?["policies"]
                    as? [Any])
            let again = try await plan(policies)
            #expect(again.changes.isEmpty && again.unchanged == 1)
            #expect(try await plan([file]).changes.isEmpty)

            var other = file
            other["unlabeled"] = "allow"
            #expect(try await plan([other]).changes.flatMap(\.fields).map(\.field) == ["unlabeled"])
        }
    }

    // MARK: - Labels someone may set themselves (#2012)

    /// What the caller may send to create a VM in the project.
    private func newVM(_ fixture: Fixture, labels: [String: String]) async throws -> [String: Any] {
        let builder = TestDataBuilder(db: fixture.app.db)
        var image = try await Image.query(on: fixture.app.db).first()
        if image == nil {
            try await builder.createNetwork(name: "default", project: fixture.project)
            image = try await builder.createImage(project: fixture.project, uploadedBy: fixture.people["admin"]!)
        }
        return [
            "name": "new", "imageId": image!.id!.uuidString, "projectId": fixture.project.id!.uuidString, "cpu": 1,
            "memory": 1 << 30, "disk": 10 << 30, "networkName": "default", "labels": labels,
        ]
    }

    @Test("Someone creates a VM with their team's label and can use it through the team's policy")
    func ownLabel() async throws {
        try await withFixture { fixture in
            try await fixture.add(
                "teams", "allow", ["vm:operator"],
                ["who": [Self.anyTeam], "where": [fixture.shop(["sameLabels": ["team"]])]])
            try await fixture.add("create", "allow", ["vm:create", "viewer"], ["who": [Self.anyTeam]])
            // Somebody else decides what the label is.
            let lock = try await fixture.send(
                .POST, "/api/organizations/\(fixture.organization.id!)/label-locks", ["key": "team"])
            #expect(lock.status == .created, "\(lock.body.string)")
            let token = try await fixture.people["payments"]!.generateAPIKey(on: fixture.app.db)

            for labels in [["team": "search"], ["team": "payments", "class": "x"], ["owner": "payments"]] {
                let refused = try await fixture.send(
                    .POST, "/api/vms", newVM(fixture, labels: labels), as: token)
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("only set labels that you carry"), "\(refused.body.string)")
            }
            #expect(try await VM.query(on: fixture.app.db).filter(\.$name == "new").count() == 0)

            let created = try await fixture.send(
                .POST, "/api/vms", newVM(fixture, labels: ["team": "payments"]), as: token)
            #expect([.ok, .accepted].contains(created.status), "\(created.body.string)")
            let vm = try #require(try await VM.query(on: fixture.app.db).filter(\.$name == "new").first())
            #expect(vm.labels == ["team": "payments"])
            for (name, mayUse) in [("payments", true), ("search", false)] {
                let decision = try await IAMDecisionEngine.decide(
                    principal: fixture.person(name), action: "vm:restart",
                    node: IAMNode(type: .virtualMachine, id: vm.requireID()),
                    built: IAMDecisionEngine.compiledSet(fixture.app), on: fixture.app.db)
                #expect(decision.verdict.allowed == mayUse, "\(name)")
            }

            // Not afterwards, and not for a group, whose members would carry it.
            let change = try await fixture.send(.PUT, "/api/vms/\(vm.id!)", ["labels": [:]], as: token)
            #expect(change.status == .forbidden)
            try await fixture.add(
                "groups", "allow", ["group:manage"],
                [
                    "who": [Self.payments],
                    "where": [["type": "organization", "id": fixture.organization.id!.uuidString]],
                ])
            let group = try await fixture.send(
                .POST, "/api/organizations/\(fixture.organization.id!)/groups",
                ["name": "friends", "description": "", "labels": ["team": "payments"]], as: token)
            #expect(group.status == .forbidden, "\(group.body.string)")

            // Someone who may not label at all here can't do it this way either.
            try await fixture.add("frozen", "block", ["label:manage"], ["who": [Self.payments]])
            let blocked = try await fixture.send(
                .POST, "/api/vms", newVM(fixture, labels: ["team": "payments"]), as: token)
            #expect(blocked.status == .forbidden, "\(blocked.body.string)")
        }
    }

    @Test("The labels someone may set are listed, those that a policy goes by there first")
    func ownLabelList() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let group = try #require(fixture.groups["payments"])
            group.labels = ["team": "payments", "floor": "3", "area": "eu"]
            try await group.save(on: db)
            let second = App.Group(
                name: "on-call", description: "", organizationID: try fixture.organization.requireID())
            second.labels = ["area": "us"]
            try await second.save(on: db)
            try await UserGroup(
                userID: fixture.people["payments"]!.requireID(), groupID: second.requireID()
            ).save(on: db)
            try await fixture.add("read", "allow", ["viewer"], ["who": [Self.anyTeam]])
            try await fixture.add(
                "teams", "allow", ["vm:operator"],
                [
                    "who": [Self.anyTeam],
                    "where": [
                        fixture.shop(["sameLabels": ["team"]]),
                        fixture.shop(["labels": [["key": "area", "value": "us"], ["key": "floor", "value": "4"]]]),
                    ],
                ])
            func own(_ name: String, zone: DNSZone? = nil) async throws -> [OwnLabelListResponse.Item] {
                let token = try await fixture.people[name]!.generateAPIKey(on: db)
                let query = try zone.map { "?dns_zone_id=\(try $0.requireID())" } ?? ""
                let response = try await fixture.send(
                    .GET, "/api/projects/\(fixture.project.id!)/own-labels\(query)", as: token)
                try #require(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(OwnLabelListResponse.self).items
            }
            #expect(
                try await own("payments") == [
                    .init(key: "area", values: ["eu", "us"], usedInPolicies: true, prefill: false),
                    .init(key: "team", values: ["payments"], usedInPolicies: true, prefill: true),
                    .init(key: "floor", values: ["3"], usedInPolicies: false, prefill: false),
                ])
            #expect(try await own("admin").isEmpty)

            // A block that goes by a label gives nobody a reason to set it, and a label
            // that stops someone from creating isn't set for them.
            let narrowed: [String: Any] = ["everyone": true, "unlabeled": "allow"]
            func block(_ permission: String, _ key: String, _ value: String) async throws -> Policy {
                let place = try fixture.shop(["labels": [["key": key, "value": value]]])
                return try await fixture.add(
                    "\(key)-block", "block", [permission], narrowed.merging(["where": [place]]) { $1 })
            }
            _ = try await block("vm:stop", "floor", "3")
            #expect(try await own("payments").map(\.usedInPolicies) == [true, true, false])
            let everything = try await fixture.add("images", "block", ["image:create"], ["everyone": true])
            #expect(try await own("payments").filter(\.prefill).map(\.key) == ["team"])
            let create = try await fixture.add("create", "allow", ["vm:create"], ["who": [Self.payments]])
            #expect(try await own("payments").filter(\.prefill).map(\.key) == ["team"])
            let creating = try await block("vm:create", "team", "payments")
            #expect(try await own("payments").map(\.usedInPolicies) == [true, true, false])
            #expect(try await own("payments").allSatisfy { !$0.prefill })
            for policy in [create, creating] {
                #expect(try await fixture.send(.DELETE, "/api/policies/\(policy.id)").status == .noContent)
            }
            // Nor one without which a condition allows it.
            let bare = try await fixture.add(
                "create-bare", "allow", ["vm:create"],
                [
                    "who": [Self.payments],
                    "when": "!(context has newLabels && context.newLabels.hasTag(\"team\"))",
                ])
            #expect(try await own("payments").allSatisfy { !$0.prefill })
            for policy in [everything, bare] {
                #expect(try await fixture.send(.DELETE, "/api/policies/\(policy.id)").status == .noContent)
            }

            // What a block refuses would only make a form fail that fills it in.
            try await fixture.add(
                "not-us", "block", ["label:manage"],
                [
                    "who": [Self.payments],
                    "when": """
                    context has newLabels && context.newLabels.hasTag("area")
                    && context.newLabels.getTag("area").contains("us")
                    """,
                ])
            #expect(try await own("payments").map(\.values) == [["payments"], ["eu"], ["3"]])

            // A block can also refuse labels only together. Then no form sets them by itself.
            try await fixture.add(
                "in-eu", "allow", ["vm:viewer"],
                [
                    "who": [Self.anyTeam], "where": [fixture.shop(["labels": [["key": "area", "value": "eu"]]])],
                ])
            #expect(try await own("payments").filter(\.prefill).map(\.key) == ["area", "team"])
            try await fixture.add(
                "not-both", "block", ["label:manage"],
                [
                    "who": [Self.payments],
                    "when": """
                    context has newLabels && context.newLabels.hasTag("area")
                    && context.newLabels.hasTag("team")
                    """,
                ])
            #expect(try await own("payments").map(\.values) == [["eu"], ["payments"], ["3"]])
            #expect(try await own("payments").allSatisfy { !$0.prefill })

            // A record is created in its zone, which can have a block of its own.
            let zone = DNSZone(name: "shop.internal", projectID: try fixture.project.requireID())
            try await zone.save(on: db)
            #expect(try await own("payments", zone: zone).count == 3)
            try await fixture.add(
                "zone", "block", ["label:manage"],
                ["who": [Self.payments], "where": [["type": "dns_zone", "id": zone.requireID().uuidString]]])
            #expect(try await own("payments", zone: zone).isEmpty)
            #expect(try await own("payments").count == 3)

            try await fixture.add("frozen", "block", ["label:manage"], ["who": [Self.payments]])
            #expect(try await own("payments").isEmpty)

            let stranger = try await TestDataBuilder(db: db).createUser(username: "eve", email: "eve@example.com")
            let refused = try await fixture.send(
                .GET, "/api/projects/\(fixture.project.id!)/own-labels", as: stranger.generateAPIKey(on: db))
            #expect([.forbidden, .notFound].contains(refused.status))
        }
    }

    @Test("More labels than a resource may have are offered, but not filled in")
    func tooManyOwnLabels() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let person = try #require(fixture.people["payments"])
            var keys: [[String]] = []
            for number in 1...2 {
                let own = (0..<40).map { "key-\(number)-\($0)" }
                let group = App.Group(
                    name: "many-\(number)", description: "", organizationID: try fixture.organization.requireID())
                group.labels = Dictionary(uniqueKeysWithValues: own.map { ($0, "yes") })
                try await group.save(on: db)
                try await UserGroup(userID: person.requireID(), groupID: group.requireID()).save(on: db)
                keys.append(own)
            }
            try await fixture.add("read", "allow", ["viewer"], ["who": [Self.payments]])
            func prefilled() async throws -> Int {
                let response = try await fixture.send(
                    .GET, "/api/projects/\(fixture.project.id!)/own-labels", as: person.generateAPIKey(on: db))
                let items = try response.content.decode(OwnLabelListResponse.self).items
                #expect(items.count == 81)
                return items.count(where: \.prefill)
            }
            try await fixture.add(
                "first", "allow", ["vm:viewer"],
                ["who": [Self.payments], "where": [fixture.shop(["sameLabels": keys[0]])]])
            #expect(try await prefilled() == 40)
            try await fixture.add(
                "second", "allow", ["vm:viewer"],
                ["who": [Self.payments], "where": [fixture.shop(["sameLabels": keys[1]])]])
            #expect(try await prefilled() == 0)
        }
    }
}
