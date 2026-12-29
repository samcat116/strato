import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// Policies from files (#2040): plan, apply, export and stopping.
@Suite("Access Policy Files", .serialized, .postgresFixture)
struct AccessPolicySetTests {
    private typealias File = PolicyFileSet.File
    private typealias Plan = PolicyFileSet.Plan

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let shop: Project
        /// Administers the organization.
        let admin: String
        /// Administers the project "Shop" and nothing else.
        let shopAdmin: String

        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil, as token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            try await app.test(method, "/api/policies\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? admin)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        private func body(_ files: [[String: Any]], _ set: String) throws -> [String: Any] {
            ["organizationId": try organization.requireID().uuidString, "set": set, "policies": files]
        }

        func plan(_ files: [[String: Any]], set: String = "infra", as token: String? = nil) async throws -> Plan {
            let response = try await send(.POST, "/plan", body(files, set), as: token)
            try #require(response.status == .ok, "\(response.body.string)")
            return try response.content.decode(Plan.self)
        }

        /// How a plan is refused.
        func refusal(
            _ files: [[String: Any]], set: String = "infra", as token: String? = nil
        ) async throws -> (status: HTTPStatus, reason: String) {
            struct Refusal: Decodable { let reason: String }
            let response = try await send(.POST, "/plan", body(files, set), as: token)
            try #require(response.status != .ok, "\(response.body.string)")
            return (response.status, try response.content.decode(Refusal.self).reason)
        }

        func apply(
            _ files: [[String: Any]], set: String = "infra", fingerprint: String, as token: String? = nil
        ) async throws -> HTTPStatus {
            var body = try body(files, set)
            body["fingerprint"] = fingerprint
            return try await send(.POST, "/apply", body, as: token).status
        }

        /// Plans and applies, as somebody who agrees.
        @discardableResult
        func apply(_ files: [[String: Any]], set: String = "infra", as token: String? = nil) async throws -> Plan {
            let plan = try await plan(files, set: set, as: token)
            #expect(try await apply(files, set: set, fingerprint: plan.fingerprint, as: token) == .ok)
            return plan
        }

        func add(_ name: String, _ changes: [String: Any] = [:]) async throws -> UUID {
            let body: [String: Any] = [
                "name": name, "effect": "allow", "permissions": ["vm:viewer"],
                "who": [["type": "user", "id": try await user("mia").uuidString]],
                "where": [["type": "project", "id": try shop.requireID().uuidString]],
            ]
            let response = try await send(.POST, "", body.merging(changes) { $1 })
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(AccessPolicyController.Policy.self).id
        }

        func user(_ name: String) async throws -> UUID {
            try #require(try await User.query(on: app.db).filter(\.$username == name).first()).requireID()
        }

        /// Every policy by name, with the set that manages it and its revision.
        func policies() async throws -> [String: String] {
            try await AccessPolicy.query(on: app.db).all().reduce(into: [:]) {
                $0[$1.name] = "\($1.originRef ?? "-") \($1.revision) \($1.permissions.sorted().joined(separator: ","))"
            }
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        // Enough connections for a test that holds a lock while others wait for it.
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            func person(_ name: String, role: String = "member") async throws -> User {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                return user
            }
            let shop = try await builder.createProject(name: "Shop", description: "", organization: organization)
            _ = try await builder.createProject(name: "Lab", description: "", organization: organization)
            _ = try await builder.createVM(name: "web", project: shop)
            _ = try await builder.createGroup(name: "Night Shift", description: "", organization: organization)
            let petra = try await person("petra")
            try await RoleBindingService.grant(
                principalType: .user, principalID: petra.requireID(), role: .admin, nodeType: .project,
                nodeID: shop.requireID(), createdBy: nil, on: app.db)
            _ = try await person("mia")
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, shop: shop,
                    admin: person("olga", role: "admin").generateAPIKey(on: app.db),
                    shopAdmin: petra.generateAPIKey(on: app.db)))
        }
    }

    private static func file(
        _ name: String, _ permissions: [String] = ["vm:viewer"], who: [String] = ["user/mia"],
        where places: [String] = ["project/Shop"], _ more: [String: Any] = [:]
    ) -> [String: Any] {
        [
            "name": name, "effect": "allow", "permissions": permissions, "who": who, "where": places,
        ].merging(more) { $1 }
    }

    // MARK: -

    @Test("What was exported applies without changing anyone's access")
    func roundTrip() async throws {
        try await withFixture { fixture in
            let shift = try await fixture.app.db.query(Group.self).first()!.requireID().uuidString
            let web = try await VM.query(on: fixture.app.db).first()!.requireID().uuidString
            let allow = try await fixture.add(
                "night-shift",
                [
                    "description": "Nights", "permissions": ["vm:operator", "sandbox:read"],
                    "who": [["type": "group", "id": shift]], "until": "2099-01-01T00:00:00Z",
                ])
            let block = try await fixture.add(
                "keep-web",
                [
                    "effect": "block", "permissions": ["vm:delete"], "everyone": true, "who": NSNull(),
                    "except": [["type": "user", "id": try await fixture.user("petra").uuidString]],
                    "where": [["type": "virtual_machine", "id": web]], "when": "!(context has mfa && context.mfa)",
                ])
            _ = try await fixture.add("over", ["until": "2099-01-01T00:00:00Z"])
            try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "over")
                .set(\.$endsAt, to: Date(timeIntervalSince1970: 0)).update()

            let organization = try fixture.organization.requireID()
            let response = try await fixture.send(.GET, "/export?organization=\(organization)")
            let export = try response.content.decode(AccessPolicyController.Export.self)
            #expect(export.skipped.contains { $0.name == "over" && $0.reason == "It has ended" })
            let nights = try #require(export.policies.first { $0.name == "night-shift" })
            #expect(nights.who == ["group/Night Shift"] && nights.where == [.init("project/Shop")])
            #expect(try #require(export.policies.first { $0.name == "keep-web" }).where == [.init("vm/Shop/web")])

            // As they came, the way the CLI sends them back.
            let raw = try #require(
                try JSONSerialization.jsonObject(with: Data(response.body.string.utf8)) as? [String: Any])
            let files = try #require(raw["policies"] as? [[String: Any]])
            let plan = try await fixture.apply(files)
            #expect(plan.changes.count == files.count && plan.changes.allSatisfy { $0.kind == .takeOver })
            #expect(plan.changes.allSatisfy { $0.fields.isEmpty })
            #expect(plan.access.isEmpty)
            for id in [allow, block] {
                let policy = try #require(try await AccessPolicy.find(id, on: fixture.app.db))
                #expect(policy.origin == .files && policy.originRef == "infra")
            }

            let again = try await fixture.plan(files)
            #expect(again.changes.isEmpty && again.unchanged == files.count)
            // Now they are the set's.
            let own = try await fixture.send(.GET, "/export?organization=\(organization)&set=infra")
            #expect(try own.content.decode(AccessPolicyController.Export.self).policies.count == files.count)
            let rest = try await fixture.send(.GET, "/export?organization=\(organization)")
            #expect(try rest.content.decode(AccessPolicyController.Export.self).policies.isEmpty)
        }
    }

    @Test("An apply adds, changes and removes, and leaves everything else alone")
    func wholeSet() async throws {
        try await withFixture { fixture in
            _ = try await fixture.add("by-hand")
            try await fixture.apply([Self.file("theirs", ["vm:read"])], set: "other")
            try await fixture.apply([Self.file("stays"), Self.file("changes"), Self.file("goes", ["volume:read"])])
            let before = try await fixture.policies()

            let next = [
                Self.file("stays"), Self.file("changes", ["vm:operator"]), Self.file("new", who: ["user/petra"]),
            ]
            let plan = try await fixture.plan(next)
            #expect(plan.changes.map(\.name) == ["changes", "goes", "new"])
            #expect(plan.changes.map(\.kind) == [.change, .remove, .add] && plan.unchanged == 1)
            let field = try #require(plan.changes.first?.fields.first)
            #expect(plan.changes[0].fields.count == 1 && field.field == "allow")
            #expect(field.before == ["vm:viewer"] && field.after == ["vm:operator"])
            let mia = try #require(plan.access.first { $0.who == "user/mia" })
            #expect(mia.where == "project/Shop" && mia.effect == .allow)
            #expect(mia.added.contains("vm:restart") && !mia.added.contains("vm:read"))
            #expect(mia.removed == ["volume:read"])
            #expect(plan.access.contains { $0.who == "user/petra" && $0.added.contains("vm:read") })
            #expect(try await fixture.policies() == before, "A plan changes nothing")

            #expect(try await fixture.apply(next, fingerprint: plan.fingerprint) == .ok)
            let after = try await fixture.policies()
            #expect(after["goes"] == nil && after["new"] == "infra 1 vm:viewer")
            #expect(after["changes"] == "infra 2 vm:operator")
            for name in ["stays", "by-hand", "theirs"] { #expect(after[name] == before[name]) }
        }
    }

    @Test("A plan shows the label keys that a block locks, and applying it locks them")
    func locksLabels() async throws {
        try await withFixture { fixture in
            func block(_ condition: String, where place: String = "organization/Acme") -> [String: Any] {
                [
                    "name": "keep", "effect": "block", "permissions": ["vm:delete"], "everyone": true,
                    "where": [place], "when": condition,
                ]
            }
            func locks() async throws -> [String] {
                try await LabelKeyLock.query(on: fixture.app.db).sort(\.$key).all().map(\.key)
            }
            func shown(_ plan: Plan) -> [[String]] {
                plan.changes.flatMap(\.fields).filter { $0.field == "locked labels" }.map(\.after)
            }
            let first = [block(#"!resource.hasTag("class")"#)]
            #expect(try await shown(fixture.plan(first)) == [["class"]])
            #expect(try await locks().isEmpty)
            try await fixture.apply(first)
            #expect(try await locks() == ["class"])

            // A change locks what it adds. A plan that would lock more than it said is outdated.
            let second = [block(#"!resource.hasTag("class") || resource.hasTag("tier")"#)]
            _ = try await LabelKeyLocks.lock(
                ["tier"], at: IAMNode(type: .organization, id: try fixture.organization.requireID()), createdBy: nil,
                on: fixture.app.db)
            let plan = try await fixture.plan(second)
            #expect(shown(plan).isEmpty)
            try await LabelKeyLock.query(on: fixture.app.db).filter(\.$key == "tier").delete()
            #expect(try await fixture.apply(second, fingerprint: plan.fingerprint) == .conflict)
            #expect(try await shown(fixture.apply(second)) == [["tier"]])
            #expect(try await locks() == ["class", "tier"])

            // So is one that would lock the same key in one more place.
            let organization = try fixture.organization.requireID()
            var places: [IAMNode] = []
            for name in ["East", "West"] {
                let folder = try await fixture.builder.createOU(
                    name: name, description: "", organization: fixture.organization)
                places.append(IAMNode(type: .organizationalUnit, id: try folder.requireID()))
            }
            try await LabelKeyLock.query(on: fixture.app.db).delete()
            _ = try await LabelKeyLocks.lock(["class"], at: places[0], createdBy: nil, on: fixture.app.db)
            var both = first[0]
            (both["name"], both["where"]) = ("folders", ["folder/East", "folder/West"])
            let inWest = try await fixture.plan([both], set: "folders")
            try await LabelKeyLock.query(on: fixture.app.db).delete()
            #expect(try await fixture.apply([both], set: "folders", fingerprint: inWest.fingerprint) == .conflict)
            #expect(try await shown(fixture.apply([both], set: "folders")) == [["class"]])
            #expect(
                try await Set(LabelKeyLock.query(on: fixture.app.db).all().map(\.place)) == Set(places))

            // Someone who may set policies there but not change labels can't apply it.
            _ = try await fixture.add(
                "authors",
                [
                    "permissions": ["iam:setPolicy", "iam:readPolicy"],
                    "where": [["type": "organization", "id": organization.uuidString]],
                ])
            try await LabelKeyLock.query(on: fixture.app.db).delete()
            let mia = try #require(try await User.query(on: fixture.app.db).filter(\.$username == "mia").first())
            var renamed = first[0]
            renamed["name"] = "keep-too"
            let locked = try await fixture.refusal([renamed], set: "other", as: mia.generateAPIKey(on: fixture.app.db))
            #expect(locked.status == .forbidden)
            #expect(
                locked.reason.hasPrefix("'keep-too'") && locked.reason.contains("'label:manage'")
                    && !locked.reason.contains("lockLabelKeys"), "\(locked.reason)")
        }
    }

    @Test("Moving a permission to another policy shows no change of access")
    func movedPermission() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("a", ["vm:read", "vm:restart"]), Self.file("b", ["volume:read"])])
            let plan = try await fixture.plan([
                Self.file("a", ["vm:read"]), Self.file("b", ["volume:read", "vm:restart"]),
            ])
            #expect(plan.changes.count == 2 && plan.access.isEmpty)
            // The part that another policy still gives isn't lost either.
            try await fixture.apply([Self.file("a", ["vm:read"]), Self.file("b", ["vm:read", "vm:restart"])])
            let less = try await fixture.plan([Self.file("a", ["vm:read"])])
            #expect(less.access.map(\.removed) == [["vm:restart"]])
        }
    }

    @Test("Leaving somebody out of a block, or no longer, shows in the plan")
    func exceptions() async throws {
        try await withFixture { fixture in
            func block(_ except: [String], _ permissions: [String] = ["vm:delete"]) -> [String: Any] {
                var file = Self.file("hold", permissions, ["effect": "block", "everyone": true, "except": except])
                file["who"] = nil
                return file
            }
            let added = try await fixture.apply([block(["user/mia"])])
            #expect(added.access.map(\.who) == [nil], "Nothing changes for someone who is left out from the start")

            let stops = try await fixture.apply([block([])])
            #expect(stops.access.map(\.effect) == [.block] && stops.access.map(\.who) == ["user/mia"])
            #expect(stops.access.map(\.added) == [["vm:delete"]] && stops.access.map(\.removed) == [[]])

            let starts = try await fixture.apply([block(["user/petra"])])
            #expect(starts.access.map(\.who) == ["user/petra"])
            #expect(starts.access.map(\.removed) == [["vm:delete"]] && starts.access.map(\.added) == [[]])

            // With other permissions too, each is told what changes for them.
            let both = try await fixture.plan([block(["user/mia"], ["vm:restart"])])
            #expect(both.access.map(\.who) == [nil, "user/mia", "user/petra"])
            #expect(both.access.map(\.added) == [["vm:restart"], [], ["vm:restart"]])
            #expect(both.access.map(\.removed) == [["vm:delete"], ["vm:delete"], []])

            // An allow has no exceptions to compare with.
            let allow = try await fixture.plan([Self.file("hold", ["vm:delete"])])
            #expect(allow.access.map(\.effect) == [.block, .allow] && allow.access.map(\.who) == [nil, "user/mia"])
        }
    }

    @Test("A condition that comes, goes or changes shows in the plan")
    func conditions() async throws {
        try await withFixture { fixture in
            func file(_ condition: String?) -> [[String: Any]] {
                [Self.file("ops", ["vm:restart"], condition.map { ["when": $0] } ?? [:])]
            }
            let production = "resource has environment && resource.environment == \"production\""
            let first = try await fixture.apply(file(production))
            #expect(first.access.map(\.conditional) == [true] && first.access.map(\.added) == [["vm:restart"]])

            let other = try await fixture.plan(file("!(\(production))"))
            #expect(other.access.map(\.conditional) == [true, true])
            #expect(other.access.map(\.removed) == [["vm:restart"], []])
            #expect(other.access.map(\.added) == [[], ["vm:restart"]])

            // Without it, they always may.
            let always = try await fixture.plan(file(nil))
            #expect(always.access.map(\.conditional) == [false, true])
            #expect(always.access.map(\.added) == [["vm:restart"], []])
            #expect(always.access.map(\.removed) == [[], ["vm:restart"]])
        }
    }

    @Test("An allow can become a block")
    func otherEffect() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("nights", ["vm:restart"])])
            let block = [Self.file("nights", ["vm:restart"], ["effect": "block"])]
            let plan = try await fixture.apply(block)
            #expect(plan.changes.map(\.kind) == [.change])
            #expect(Set(plan.changes[0].fields.map(\.field)) == ["allow", "block"])
            #expect(plan.access.map(\.effect) == [.allow, .block])
            let policy = try #require(
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "nights").first())
            #expect(policy.effect == .block)
            #expect(try await fixture.plan(block).changes.isEmpty)
        }
    }

    @Test("An apply does what was planned, or nothing")
    func agreedPlan() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("one"), Self.file("two")])
            let next = [Self.file("one", ["vm:operator"]), Self.file("two", ["vm:operator"])]
            let plan = try await fixture.plan(next)

            // Other files than the ones that were planned.
            let others = [Self.file("one", ["vm:editor"]), Self.file("two", ["vm:operator"])]
            #expect(try await fixture.apply(others, fingerprint: plan.fingerprint) == .conflict)
            // The same files in another order are the same plan.
            #expect(try await fixture.plan(next.reversed()).fingerprint == plan.fingerprint)
            // Another set.
            #expect(try await fixture.apply(next, set: "copy", fingerprint: plan.fingerprint) == .conflict)
            // The policies changed since.
            try await fixture.apply([Self.file("one", ["vm:read"]), Self.file("two")])
            let before = try await fixture.policies()
            #expect(try await fixture.apply(next, fingerprint: plan.fingerprint) == .conflict)
            #expect(try await fixture.policies() == before)

            let body: [String: Any] = [
                "organizationId": try fixture.organization.requireID().uuidString, "set": "infra", "policies": next,
            ]
            #expect(try await fixture.send(.POST, "/apply", body).status == .badRequest, "An apply takes a plan")
        }
    }

    @Test("Someone who left since the plan isn't let back in by it")
    func departed() async throws {
        try await withFixture { fixture in
            let files = [Self.file("ops", who: ["user/mia", "user/petra"]), Self.file("other")]
            try await fixture.apply(files)
            let next = [files[0], Self.file("other", ["vm:operator"])]
            let plan = try await fixture.plan(next)
            #expect(plan.changes.map(\.name) == ["other"])

            // As when they leave the organization, which takes them out of each
            // policy and leaves its revision.
            let petra = try await fixture.user("petra")
            try await RoleBinding.query(on: fixture.app.db).filter(\.$principalID == petra)
                .filter(\.$policyID != nil).delete()
            #expect(try await fixture.apply(next, fingerprint: plan.fingerprint) == .conflict)
            #expect(try await fixture.plan(next).changes.map(\.name) == ["ops", "other"])
        }
    }

    @Test("A place in another organization is refused")
    func otherOrganization() async throws {
        try await withFixture { fixture in
            let olga = try #require(try await User.find(fixture.user("olga"), on: fixture.app.db))
            let other = try await fixture.builder.createOrganization(name: "Beta")
            try await fixture.builder.addUserToOrganization(user: olga, organization: other, role: "admin")
            let theirs = try await fixture.builder.createProject(name: "Far", description: "", organization: other)
            let refused = try await fixture.refusal([
                Self.file("far", where: ["project/\(try theirs.requireID().uuidString)"])
            ])
            #expect(refused.status == .badRequest && refused.reason.hasPrefix("'far': "), "\(refused.reason)")
            #expect(try await fixture.policies()["far"] == nil)
        }
    }

    @Test("Two applies of one plan at once: one works")
    func atOnce() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("one")])
            let next = [Self.file("one", ["vm:operator"]), Self.file("two")]
            #expect(try await atOnce([next, next], in: fixture) == [.ok, .conflict])
            #expect(try await fixture.policies()["one"] == "infra 2 vm:operator")
        }
    }

    @Test("Two applies at once that change different policies: one works, as each speaks for the whole set")
    func atOnceElsewhere() async throws {
        try await withFixture { fixture in
            let (one, two) = (Self.file("one"), Self.file("two"))
            try await fixture.apply([one, two])
            let statuses = try await atOnce(
                [[Self.file("one", ["vm:operator"]), two], [one, Self.file("two", ["vm:operator"])]], in: fixture)
            #expect(statuses == [.ok, .conflict])
            #expect(try await fixture.policies().values.count { $0 == "infra 2 vm:operator" } == 1)
        }
    }

    /// Plans each, and applies them so that all have read the policies before any
    /// of them writes.
    private func atOnce(_ sets: [[[String: Any]]], in fixture: Fixture) async throws -> [HTTPStatus] {
        let organizationID = try fixture.organization.requireID()
        var bodies: [Data] = []
        for files in sets {
            let plan = try await fixture.plan(files)
            bodies.append(
                try JSONSerialization.data(withJSONObject: [
                    "organizationId": organizationID.uuidString, "set": "infra", "policies": files,
                    "fingerprint": plan.fingerprint,
                ]))
        }
        let (app, admin) = (fixture.app, fixture.admin)
        let applies = try await app.db.transaction { [bodies] db in
            let sql = try #require(db as? any SQLDatabase)
            try await sql.raw("SELECT id FROM organizations WHERE id = \(bind: organizationID) FOR UPDATE").run()
            let applies = bodies.map { body in
                Task {
                    var status = HTTPStatus.internalServerError
                    try await app.test(.POST, "/api/policies/apply") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: admin)
                        req.headers.contentType = .json
                        req.body = ByteBuffer(data: body)
                    } afterResponse: {
                        status = $0.status
                    }
                    return status
                }
            }
            try await waitForLockWaiters(bodies.count, on: app.db)
            return applies
        }
        var statuses: [HTTPStatus] = []
        for apply in applies { statuses.append(try await apply.value) }
        return statuses.sorted { $0.code < $1.code }
    }

    @Test("A mistake in one file stops all of them, and names the file")
    func mistakes() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("fine")])
            let before = try await fixture.policies()
            let next = Self.file("fine", ["vm:operator"])
            for (bad, status): ([String: Any], HTTPStatus) in [
                (Self.file("bad", ["vm:nothing"]), .badRequest), (Self.file("bad", who: ["user/nobody"]), .badRequest),
                (Self.file("bad", where: ["project/Nowhere"]), .badRequest), (Self.file("bad", who: []), .badRequest),
                (Self.file("bad").merging(["until": "2020-01-01T00:00:00Z"]) { $1 }, .badRequest),
                (Self.file("bad").merging(["when": "resource.nothing == 1"]) { $1 }, .badRequest),
                (Self.file("bad", ["network:announce"]), .forbidden), (next, .badRequest),
            ] {
                let refused = try await fixture.refusal([next, bad])
                #expect(refused.status == status, "\(bad): \(refused.reason)")
            }
            #expect(try await fixture.refusal([next, Self.file("bad", ["vm:nothing"])]).reason.hasPrefix("'bad': "))
            #expect(try await fixture.refusal([]).status == .badRequest)
            #expect(try await fixture.policies() == before)
        }
    }

    @Test("A name that something else has is refused, all of them at once")
    func takenNames() async throws {
        try await withFixture { fixture in
            _ = try await fixture.add("by-hand")
            _ = try await fixture.add("same")
            try await fixture.apply([Self.file("theirs")], set: "other")
            let refused = try await fixture.refusal([
                Self.file("by-hand", ["vm:operator"]), Self.file("theirs"), Self.file("same"), Self.file("new"),
            ])
            #expect(refused.status == .conflict)
            #expect(refused.reason.contains("'by-hand'") && refused.reason.contains("'theirs'"))
            #expect(refused.reason.contains("from the files 'other'") && !refused.reason.contains("'same'"))

            // Someone who can't see it learns no more than that the name is taken.
            let lab = try #require(
                try await Project.query(on: fixture.app.db).filter(\.$name == "Lab").first()
            ).requireID().uuidString
            _ = try await fixture.add("hidden", ["where": [["type": "project", "id": lab]]])
            let hidden = try await fixture.refusal([Self.file("hidden")], as: fixture.shopAdmin)
            #expect(hidden.reason == "'hidden': the organization already has a policy of that name")
        }
    }

    @Test("Files that have none of a set's policies don't empty it")
    func otherRepository() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("one"), Self.file("two")], set: "policies")
            let refused = try await fixture.refusal([Self.file("three")], set: "policies")
            #expect(refused.status == .conflict && refused.reason.contains("another name"))
            #expect(try await fixture.plan([Self.file("one"), Self.file("three")], set: "policies").changes.count == 2)
        }
    }

    @Test("Applying a set takes control of every place it reaches")
    func control() async throws {
        try await withFixture { fixture in
            // A project admin has a set of their own.
            try await fixture.apply([Self.file("shop")], set: "shop", as: fixture.shopAdmin)
            #expect(
                try await fixture.refusal([Self.file("lab", where: ["project/Lab"])], as: fixture.shopAdmin).status
                    == .badRequest)

            let both = [Self.file("shop-2"), Self.file("lab", where: ["project/Lab"])]
            try await fixture.apply(both)
            for files in [both, [Self.file("shop-2")], [Self.file("shop-2", ["vm:operator"])]] {
                let refused = try await fixture.refusal(files, as: fixture.shopAdmin)
                #expect(refused.status == .forbidden || refused.status == .badRequest, "\(refused.reason)")
            }
            // Whoever may only read is refused too.
            let mia = try #require(try await User.query(on: fixture.app.db).filter(\.$username == "mia").first())
            let member = try await mia.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.refusal([Self.file("mine")], set: "mine", as: member).status != .ok)
        }
    }

    @Test("A policy from files is changed there, until somebody stops that")
    func detach() async throws {
        try await withFixture { fixture in
            try await fixture.apply([Self.file("one"), Self.file("two")])
            let one = try #require(
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "one").first()
            ).requireID()
            func shown(as token: String? = nil) async throws -> AccessPolicyController.Policy {
                try await fixture.send(.GET, "/\(one)", as: token).content.decode(AccessPolicyController.Policy.self)
            }
            let before = try await shown()
            #expect(!before.canChange && before.canDetach)
            let change: [String: Any] = ["revision": 1, "permissions": ["vm:operator"]]
            #expect(try await fixture.send(.PATCH, "/\(one)", change).status == .conflict)
            #expect(try await fixture.send(.DELETE, "/\(one)").status == .conflict)

            let plan = try await fixture.plan([Self.file("two")])
            let detached = try await fixture.send(.POST, "/\(one)/detach")
            #expect(detached.status == .ok)
            let policy = try detached.content.decode(AccessPolicyController.Policy.self)
            #expect(policy.canChange && !policy.canDetach && policy.originRef == nil && policy.revision == 2)
            #expect(try await fixture.send(.POST, "/\(one)/detach").status == .conflict)

            // The plan would have removed it.
            #expect(try await fixture.apply([Self.file("two")], fingerprint: plan.fingerprint) == .conflict)
            // Now its file may go, and the policy stays.
            #expect(try await fixture.plan([Self.file("two")]).changes.isEmpty)
            #expect(
                try await fixture.send(.PATCH, "/\(one)", ["revision": 2, "permissions": ["vm:operator"]]).status == .ok
            )
            #expect(try await fixture.refusal([Self.file("one"), Self.file("two")]).status == .conflict)
        }
    }

    @Test("An apply can't take away the last admin")
    func lastAdministrator() async throws {
        try await withFixture { fixture in
            let admin = Self.file("admins", ["admin"], who: ["user/olga"], where: ["organization/Acme"])
            try await fixture.apply([admin, Self.file("one")])
            // The one that the organization started with.
            let first = try #require(
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$permissions == ["admin"])
                    .filter(\.$origin == .manual).all().first { $0.name.contains("acme") })
            #expect(try await fixture.send(.DELETE, "/\(first.requireID())").status == .noContent)

            let before = try await fixture.policies()
            #expect(try await fixture.refusal([Self.file("one")]).status == .conflict)
            let ends = admin.merging(["until": "2099-01-01T00:00:00Z"]) { $1 }
            #expect(try await fixture.refusal([ends, Self.file("one")]).status == .conflict)
            #expect(try await fixture.policies() == before)

            // Handing over in one apply works.
            let next = Self.file("owners", ["admin"], who: ["user/petra"], where: ["organization/Acme"])
            #expect(try await fixture.plan([next, Self.file("one")]).changes.map(\.kind) == [.remove, .add])
        }
    }
}
