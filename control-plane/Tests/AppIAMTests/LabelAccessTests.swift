import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// Labels as part of access decisions, and the locks that keep people from
/// changing them to get around one (issue #1842). That every way to copy a
/// resource respects a lock is checked in `StorageLabelsTests`.
@Suite("Label Access", .serialized, .postgresFixture)
struct LabelAccessTests {
    private struct Fixture {
        let app: Application
        let organization: Organization
        let folder: OrganizationalUnit
        /// In the folder.
        let project: Project
        let vm: VM
        let admin: String
        /// An admin of the project, and of nothing above it.
        let projectAdmin: String

        var organizationNode: IAMNode { get throws { IAMNode(type: .organization, id: try organization.requireID()) } }
        var folderNode: IAMNode { get throws { IAMNode(type: .organizationalUnit, id: try folder.requireID()) } }
        var projectNode: IAMNode { get throws { IAMNode(type: .project, id: try project.requireID()) } }
        var vmNode: IAMNode { get throws { IAMNode(type: .virtualMachine, id: try vm.requireID()) } }
        var locksPath: String { get throws { "/api/organizations/\(try organization.requireID())/label-locks" } }
        var vmPath: String { get throws { "/api/vms/\(try vm.requireID())" } }
        var projectPath: String { get throws { "/api/projects/\(try project.requireID())" } }

        @discardableResult
        func send(
            _ method: HTTPMethod, _ path: String, as token: String, _ body: (some Content)?
        ) async throws -> TestingHTTPResponse {
            var result: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let body { try req.content.encode(body) }
            } afterResponse: { response in
                result = response
            }
            return try #require(result)
        }

        func get(_ path: String, as token: String) async throws -> TestingHTTPResponse {
            try await send(.GET, path, as: token, nil as Body?)
        }

        /// Whether the caller of `token` may do `action`, as enforcement decides it.
        func may(_ action: String, on node: IAMNode, as token: String) async throws -> Bool {
            let response = try await send(
                .POST, "/api/authorization/check", as: token,
                AuthorizationController.CheckRequest(checks: [.init(key: "it", action: action, node: node)]))
            let results = try response.content.decode(AuthorizationController.CheckResponse.self).results
            return try #require(results["it"])
        }

        func setLabels(_ labels: [String: String], ofVMAs token: String) async throws -> TestingHTTPResponse {
            try await send(.PUT, vmPath, as: token, Body(labels: labels))
        }

        func labels() async throws -> [String: String] {
            try #require(await VM.find(vm.id, on: app.db)).labels
        }

        @discardableResult
        func lock(_ key: String, inFolder: Bool = false, as token: String? = nil) async throws -> TestingHTTPResponse {
            try await send(
                .POST, locksPath, as: token ?? admin,
                CreateLabelLockRequest(key: key, folderId: inFolder ? try folder.requireID() : nil))
        }

        /// Attaches a forbid, which must be contained in its node.
        func forbid(
            _ action: String, in node: IAMNode, when condition: String, lockLabelKeys: [String]? = nil,
            as token: String? = nil
        ) async throws -> TestingHTTPResponse {
            let text = """
                forbid(principal, action == Action::"\(action)", resource in \(node.cedarUID.cedarLiteral))
                when { \(condition) };
                """
            return try await send(
                .POST, "/api/iam/guardrails", as: token ?? admin,
                GuardrailController.CreateGuardrailRequest(
                    name: "rule-\(UUID().uuidString.prefix(8).lowercased())", description: nil, effect: nil,
                    nodeType: node.type.rawValue, nodeId: node.id.uuidString, actions: nil, principalMatch: nil,
                    resourceMatch: nil, cedarText: text, enabled: nil, lockLabelKeys: lockLabelKeys))
        }
    }

    private struct Body: Content {
        var name: String?
        var description: String?
        var labels: [String: String]?
        var annotations: [String: String]?
        var projectId: UUID?
        var sizeGB: Int?
        var organizationalUnitId: UUID?
        var organizationId: UUID?
        var newParentOuId: UUID?
        var type: String?
        var value: String?
    }

    private static let isScratch = #"resource.hasTag("class") && resource.getTag("class").contains("scratch")"#

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.acceptsOlderRules = true
            // Which grants a guardrail narrows isn't the subject here.
            app.guardrailAnalyzer = PermissiveGuardrailAnalyzer()
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Access Org")
            let folder = try await builder.createOU(name: "Platform", description: "d", organization: organization)
            let project = try await builder.createProject(name: "Web", description: "d", ou: folder)
            let vm = try await builder.createVM(name: "web-1", project: project)

            var tokens: [String] = []
            for (name, role) in [("admin", "admin"), ("project-admin", "member")] {
                let user = try await builder.createUser(username: "access-\(name)", email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                user.currentOrganizationId = try organization.requireID()
                try await user.save(on: app.db)
                if name == "project-admin" {
                    try await RoleBindingService.grant(
                        principalType: .user, principalID: user.requireID(), role: .admin,
                        nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
                }
                tokens.append(try await user.generateAPIKey(on: app.db))
            }
            let fixture = Fixture(
                app: app, organization: organization, folder: folder, project: project, vm: vm,
                admin: tokens[0], projectAdmin: tokens[1])
            try await withLabelHistoryChecked(app) { try await test(fixture) }
        }
    }

    private func expectLocked(
        _ response: TestingHTTPResponse, _ key: String, at place: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(response.status == .forbidden, sourceLocation: sourceLocation)
        #expect(
            response.body.string.contains("The label '\(key)' is locked at \(place)"),
            "\(response.body.string)", sourceLocation: sourceLocation)
    }

    // MARK: - Reading

    @Test("A rule reads the labels of the resource itself, not its annotations and not its project's labels")
    func rulesReadOwnLabels() async throws {
        try await withFixture { fixture in
            let written = try await fixture.forbid("vm:delete", in: fixture.organizationNode, when: Self.isScratch)
            #expect(written.status == .created, "\(written.body.string)")
            func mayDelete() async throws -> Bool {
                try await fixture.may("vm:delete", on: fixture.vmNode, as: fixture.admin)
            }
            #expect(try await mayDelete())

            // Neither an annotation nor a label of what it is in counts.
            let annotated = Body(annotations: ["class": "scratch"])
            #expect(try await fixture.send(.PUT, fixture.vmPath, as: fixture.admin, annotated).status == .ok)
            let labeled = Body(labels: ["class": "scratch"])
            #expect(try await fixture.send(.PUT, fixture.projectPath, as: fixture.admin, labeled).status == .ok)
            #expect(try await mayDelete())

            #expect(try await fixture.setLabels(["class": "production"], ofVMAs: fixture.admin).status == .ok)
            #expect(try await mayDelete())
            #expect(try await fixture.setLabels(["class": "scratch"], ofVMAs: fixture.admin).status == .ok)
            #expect(try await !mayDelete())
            // Nothing else about the VM changes.
            #expect(try await fixture.may("vm:start", on: fixture.vmNode, as: fixture.admin))
        }
    }

    @Test("A rule on projects, folders and organizations reads their labels")
    func rulesReadContainerLabels() async throws {
        try await withFixture { fixture in
            let written = try await fixture.forbid("vm:create", in: fixture.organizationNode, when: Self.isScratch)
            #expect(written.status == .created, "\(written.body.string)")
            #expect(try await fixture.may("vm:create", on: fixture.projectNode, as: fixture.projectAdmin))

            let labeled = Body(labels: ["class": "scratch"])
            #expect(try await fixture.send(.PUT, fixture.projectPath, as: fixture.admin, labeled).status == .ok)
            #expect(try await !fixture.may("vm:create", on: fixture.projectNode, as: fixture.projectAdmin))
        }
    }

    @Test("A zone keeps its labels for later checks when one of its records is looked up first")
    func zoneLabelsAfterARecord() async throws {
        try await withFixture { fixture in
            let userID = try #require(await User.query(on: fixture.app.db).first()).requireID()
            let zone = DNSZone(
                name: "labels.internal", projectID: try fixture.project.requireID(), createdByID: userID)
            zone.labels = ["class": "scratch"]
            try await zone.save(labelsBy: .user(userID), on: fixture.app.db)
            let record = DNSRecord(
                zoneID: try zone.requireID(), name: "www", type: .a, value: "10.0.0.5", createdByID: userID)
            try await record.save(on: fixture.app.db)

            let cache = IAMRequestCache()
            _ = try await IAMResourceTree.resolve(
                IAMNode(type: .dnsRecord, id: record.requireID()), cache: cache, on: fixture.app.db)
            let resolved = try await IAMResourceTree.resolve(
                IAMNode(type: .dnsZone, id: zone.requireID()), cache: cache, on: fixture.app.db)
            #expect(resolved.leaf.labels == ["class": "scratch"])
        }
    }

    @Test("A rule can require a label on what is created, and sees the labels that a change asks for")
    func rulesReadRequestedLabels() async throws {
        try await withFixture { fixture in
            let written = try await fixture.forbid(
                "volume:create", in: fixture.folderNode,
                when: #"context has newLabels && !context.newLabels.hasTag("team")"#, lockLabelKeys: [])
            #expect(written.status == .created, "\(written.body.string)")
            // Asked in general, with no labels to look at, the answer is yes.
            #expect(try await fixture.may("volume:create", on: fixture.projectNode, as: fixture.projectAdmin))

            var volume = Body(name: "data", projectId: try fixture.project.requireID(), sizeGB: 1)
            for labels in [nil, [:], ["tier": "prod"]] as [[String: String]?] {
                volume.labels = labels
                let refused = try await fixture.send(.POST, "/api/volumes", as: fixture.projectAdmin, volume)
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("It depends on the labels"), "\(refused.body.string)")
            }
            #expect(try await Volume.query(on: fixture.app.db).count() == 0)
            volume.labels = ["team": "web"]
            let created = try await fixture.send(.POST, "/api/volumes", as: fixture.projectAdmin, volume)
            #expect([.ok, .accepted].contains(created.status), "\(created.body.string)")

            let relabeling = try await fixture.forbid(
                "label:manage", in: fixture.folderNode,
                when: """
                    resource is VM && context has newLabels && context.newLabels.hasTag("class") \
                    && context.newLabels.getTag("class").contains("scratch")
                    """, lockLabelKeys: [])
            #expect(relabeling.status == .created, "\(relabeling.body.string)")
            #expect(try await fixture.setLabels(["class": "prod"], ofVMAs: fixture.projectAdmin).status == .ok)
            #expect(
                try await fixture.setLabels(["class": "scratch"], ofVMAs: fixture.projectAdmin).status == .forbidden)
            #expect(try await fixture.labels() == ["class": "prod"])
        }
    }

    // MARK: - Locks

    @Test("A project admin changes ordinary labels but not a locked one, and is told where it is locked")
    func lockedLabel() async throws {
        try await withFixture { fixture in
            #expect(
                try await fixture.setLabels(["class": "prod", "tier": "one"], ofVMAs: fixture.admin).status == .ok)
            #expect(try await fixture.lock("class").status == .created)
            #expect(try await fixture.lock("zone", inFolder: true).status == .created)

            // An ordinary label, with the locked one sent back unchanged.
            for labels in [["class": "prod", "tier": "two"], ["class": "prod"], ["class": "prod", "team": "web"]] {
                #expect(try await fixture.setLabels(labels, ofVMAs: fixture.projectAdmin).status == .ok)
            }
            let place = "the organization 'Access Org'"
            for labels in [["class": "scratch", "team": "web"], ["team": "web"], [:]] {
                expectLocked(try await fixture.setLabels(labels, ofVMAs: fixture.projectAdmin), "class", at: place)
            }
            expectLocked(
                try await fixture.setLabels(
                    ["class": "prod", "team": "web", "zone": "a"], ofVMAs: fixture.projectAdmin),
                "zone", at: "the folder 'Platform'")
            #expect(try await fixture.labels() == ["class": "prod", "team": "web"])

            // Setting it on something new, and on the project itself.
            var volume = Body(name: "data", projectId: try fixture.project.requireID(), sizeGB: 1)
            volume.labels = ["class": "prod"]
            expectLocked(
                try await fixture.send(.POST, "/api/volumes", as: fixture.projectAdmin, volume), "class", at: place)
            #expect(try await Volume.query(on: fixture.app.db).count() == 0)
            volume.labels = ["team": "web"]
            let created = try await fixture.send(.POST, "/api/volumes", as: fixture.projectAdmin, volume)
            #expect([.ok, .accepted].contains(created.status), "\(created.body.string)")
            expectLocked(
                try await fixture.send(
                    .PUT, fixture.projectPath, as: fixture.projectAdmin, Body(labels: ["class": "prod"])),
                "class", at: place)

            #expect(try await fixture.setLabels(["class": "scratch"], ofVMAs: fixture.admin).status == .ok)
        }
    }

    @Test(
        "An update decided on labels that changed meanwhile is refused, so it can't undo a locked one",
        arguments: ["vms", "projects", "organizational_units", "organizations"])
    func lockedLabelChangedMeanwhile(table: String) async throws {
        try await withFixture { fixture in
            let organizationID = try fixture.organization.requireID()
            let folderID = try fixture.folder.requireID()
            let (id, path, caller) =
                switch table {
                case "vms": (try fixture.vm.requireID(), try fixture.vmPath, fixture.projectAdmin)
                case "projects": (try fixture.project.requireID(), try fixture.projectPath, fixture.projectAdmin)
                case "organizations": (organizationID, "/api/organizations/\(organizationID)", fixture.admin)
                default: (folderID, "/api/organizations/\(organizationID)/ous/\(folderID)", fixture.admin)
                }
            try await fixture.lock("class")
            let somebodyElse = try #require(await User.query(on: fixture.app.db).first()).requireID()

            let update = try await fixture.app.db.transaction { db in
                try await LabelChange.attribute(to: .user(somebodyElse), on: db)
                let sql = try #require(db as? any SQLDatabase)
                try await sql.raw(
                    """
                    UPDATE \(ident: table) SET labels = '{"class": "secret"}'::jsonb WHERE id = \(bind: id)
                    """
                ).run()
                let update = Task {
                    try await fixture.send(.PUT, path, as: caller, Body(labels: ["team": "web"]))
                }
                // It read the labels before this commits, and now waits for the row.
                try await waitForSomebodyBlocked(by: sql)
                return update
            }

            let refused = try await update.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            let labels = try await sql.raw("SELECT labels FROM \(ident: table) WHERE id = \(bind: id)")
                .first(decodingColumn: "labels", as: [String: String].self)
            #expect(labels == ["class": "secret"])
        }
    }

    @Test("Whoever manages labels in a folder changes what is locked there, not what is locked above it")
    func lockedAboveAFolderAdmin() async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let user = try await builder.createUser(username: "access-folder", email: "folder@example.com")
            try await builder.addUserToOrganization(user: user, organization: fixture.organization)
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.requireID(), role: .admin,
                nodeType: .organizationalUnit, nodeID: fixture.folder.requireID(), createdBy: nil, on: fixture.app.db)
            let folderAdmin = try await user.generateAPIKey(on: fixture.app.db)

            #expect(try await fixture.lock("zone", inFolder: true, as: folderAdmin).status == .created)
            #expect(try await fixture.lock("class", as: folderAdmin).status == .forbidden)
            #expect(try await fixture.lock("class").status == .created)
            #expect(try await fixture.setLabels(["zone": "a"], ofVMAs: folderAdmin).status == .ok)
            expectLocked(
                try await fixture.setLabels(["zone": "a", "class": "prod"], ofVMAs: folderAdmin),
                "class", at: "the organization 'Access Org'")
        }
    }

    @Test("Moving a project or folder in with a locked label takes the permission where it is locked")
    func movingAroundALock() async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let organizationID = try fixture.organization.requireID()
            let source = try await builder.createOU(
                name: "Drafts", description: "d", organization: fixture.organization)
            let project = try await builder.createProject(name: "Draft", description: "d", ou: source)
            let vm = try await builder.createVM(name: "draft-1", project: project)
            vm.labels = ["class": "prod"]
            try await vm.save(labelsBy: .serviceAccount(UUID()), on: fixture.app.db)

            let mover = try await mover(fixture)
            #expect(try await fixture.lock("class", inFolder: true).status == .created)
            let folderID = try fixture.folder.requireID()
            let transfer = "/api/projects/\(try project.requireID())/transfer"
            expectLocked(
                try await fixture.send(.POST, transfer, as: mover, Body(organizationalUnitId: folderID)),
                "class", at: "the folder 'Platform'")
            let move = "/api/organizations/\(organizationID)/ous/\(try source.requireID())/move"
            expectLocked(
                try await fixture.send(.POST, move, as: mover, Body(newParentOuId: folderID)),
                "class", at: "the folder 'Platform'")

            // Without the label, the same move is allowed.
            vm.labels = ["team": "web"]
            try await vm.save(labelsBy: .serviceAccount(UUID()), on: fixture.app.db)
            let moved = try await fixture.send(.POST, transfer, as: mover, Body(organizationalUnitId: folderID))
            #expect(moved.status == .ok, "\(moved.body.string)")
        }
    }

    @Test(
        "A label added while its project or folder is moved can't end up where its key is locked",
        arguments: ["project", "folder"], [true, false])
    func movingWhileLabeling(what: String, labelFirst: Bool) async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let organizationID = try fixture.organization.requireID()
            let folderID = try fixture.folder.requireID()
            let source = try await builder.createOU(
                name: "Drafts", description: "d", organization: fixture.organization)
            let sourceID = try source.requireID()
            let project = try await builder.createProject(name: "Draft", description: "d", ou: source)
            let projectID = try project.requireID()
            let vm = try await builder.createVM(name: "draft-1", project: project)
            let mover = try await mover(fixture)
            #expect(try await fixture.lock("class", inFolder: true).status == .created)
            let somebody = try #require(await User.query(on: fixture.app.db).first()).requireID()

            let waiting = try await fixture.app.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                let second: Task<TestingHTTPResponse, any Error>
                if labelFirst {
                    try await LabelKeyLocks.holdPlace(of: IAMNode(type: .virtualMachine, id: vm.requireID()), on: db)
                    let labeled = try #require(await VM.find(vm.id, on: db))
                    labeled.labels = ["class": "secret"]
                    try await labeled.save(labelsBy: .user(somebody), on: db)
                    let (path, body) =
                        what == "project"
                        ? ("/api/projects/\(projectID)/transfer", Body(organizationalUnitId: folderID))
                        : ("/api/organizations/\(organizationID)/ous/\(sourceID)/move", Body(newParentOuId: folderID))
                    second = Task { try await fixture.send(.POST, path, as: mover, body) }
                } else {
                    try await sql.raw("SELECT id FROM projects WHERE id = \(bind: projectID) FOR UPDATE").run()
                    try await sql.raw(
                        what == "project"
                            ? "UPDATE projects SET organizational_unit_id = \(bind: folderID) WHERE id = \(bind: projectID)"
                            : "UPDATE organizational_units SET parent_ou_id = \(bind: folderID) WHERE id = \(bind: sourceID)"
                    ).run()
                    let path = "/api/vms/\(try vm.requireID())"
                    second = Task {
                        try await fixture.send(.PUT, path, as: fixture.admin, Body(labels: ["class": "secret"]))
                    }
                }
                try await waitForSomebodyBlocked(by: sql)
                return second
            }

            let refused = try await waiting.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            #expect(refused.body.string.contains("locked"), "\(refused.body.string)")
            let chain = try await IAMResourceTree.ancestors(
                of: IAMNode(type: .virtualMachine, id: vm.requireID()), on: fixture.app.db)
            let labels = try #require(await VM.find(vm.id, on: fixture.app.db)).labels
            #expect(labels == (labelFirst ? ["class": "secret"] : [:]))
            #expect(chain.contains(IAMNode(type: .organizationalUnit, id: folderID)) == !labelFirst)
        }
    }

    @Test(
        "Something created while its place is moved to where a label is locked can't bring that label in",
        arguments: ["service account", "DNS record", "project"])
    func creatingWhileMoving(what: String) async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let organizationID = try fixture.organization.requireID()
            let folderID = try fixture.folder.requireID()
            let source = try await builder.createOU(
                name: "Drafts", description: "d", organization: fixture.organization)
            let sourceID = try source.requireID()
            let project = try await builder.createProject(name: "Draft", description: "d", ou: source)
            let projectID = try project.requireID()
            #expect(try await fixture.lock("class", inFolder: true).status == .created)

            var body = Body(name: "new", labels: ["class": "secret"])
            let path: String
            switch what {
            case "service account": path = "/api/projects/\(projectID)/service-accounts"
            case "project":
                path = "/api/organizations/\(organizationID)/ous/\(sourceID)/projects"
                body.description = "d"
            default:
                let zone = DNSZone(name: "labels.internal", projectID: projectID, createdByID: nil)
                try await zone.save(on: fixture.app.db)
                path = "/api/dns-zones/\(try zone.requireID())/records"
                body.type = "A"
                body.value = "10.0.0.5"
            }
            let request = body
            let waiting = try await fixture.app.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                try await sql.raw("SELECT id FROM organizational_units WHERE id = \(bind: sourceID) FOR UPDATE").run()
                try await sql.raw("SELECT id FROM projects WHERE id = \(bind: projectID) FOR UPDATE").run()
                try await sql.raw(
                    "UPDATE organizational_units SET parent_ou_id = \(bind: folderID) WHERE id = \(bind: sourceID)"
                ).run()
                let created = Task { try await fixture.send(.POST, path, as: fixture.admin, request) }
                try await waitForSomebodyBlocked(by: sql)
                return created
            }
            let refused = try await waiting.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            #expect(refused.body.string.contains("locked"), "\(refused.body.string)")
            // The same request is allowed once it is decided there, by who may.
            let made = try await fixture.send(.POST, path, as: fixture.admin, request)
            #expect([.ok, .created].contains(made.status), "\(made.body.string)")
        }
    }

    @Test("A label that is locked while something with it is created is refused, not stored unchecked")
    func creatingWhileLocking() async throws {
        try await withFixture { fixture in
            let projectID = try fixture.project.requireID()
            let organization = IAMNode(type: .organization, id: try fixture.organization.requireID())
            let path = "/api/projects/\(projectID)/service-accounts"
            let request = Body(name: "new", labels: ["class": "secret"])
            let waiting = try await fixture.app.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                try await sql.raw("SELECT id FROM projects WHERE id = \(bind: projectID) FOR UPDATE").run()
                let created = Task { try await fixture.send(.POST, path, as: fixture.projectAdmin, request) }
                try await waitForSomebodyBlocked(by: sql)
                _ = try await LabelKeyLocks.lock(["class"], at: organization, createdBy: nil, on: db)
                return created
            }
            let refused = try await waiting.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            #expect(refused.body.string.contains("locked"), "\(refused.body.string)")
            // Asked again, it is the lock that stops who may not pass it.
            #expect(try await fixture.send(.POST, path, as: fixture.projectAdmin, request).status == .forbidden)
            let made = try await fixture.send(.POST, path, as: fixture.admin, request)
            #expect([.ok, .created].contains(made.status), "\(made.body.string)")
        }
    }

    @Test("A new site that a label lock refuses isn't told that its name is taken")
    func creatingSiteWhileLocking() async throws {
        try await withFixture { fixture in
            let folder = try fixture.folderNode
            let request = Body(name: "Berlin", labels: ["class": "secret"], organizationalUnitId: folder.id)
            let waiting = try await fixture.app.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                try await sql.raw("SELECT id FROM organizational_units WHERE id = \(bind: folder.id) FOR UPDATE").run()
                let created = Task { try await fixture.send(.POST, "/api/sites", as: fixture.admin, request) }
                try await waitForSomebodyBlocked(by: sql)
                _ = try await LabelKeyLocks.lock(["class"], at: folder, createdBy: nil, on: db)
                return created
            }
            let refused = try await waiting.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            #expect(refused.body.string.contains("was just locked"), "\(refused.body.string)")

            for status in [HTTPStatus.ok, .conflict] {
                let response = try await fixture.send(.POST, "/api/sites", as: fixture.admin, request)
                #expect(response.status == status, "\(response.body.string)")
                if status == .conflict { #expect(response.body.string.contains("already exists")) }
            }
        }
    }

    /// Updates folders and projects everywhere, but manages no labels.
    private func mover(_ fixture: Fixture) async throws -> String {
        let builder = TestDataBuilder(db: fixture.app.db)
        let organizationID = try fixture.organization.requireID()
        let user = try await builder.createUser(username: "access-mover", email: "mover@example.com")
        let roleID = UUID()
        let actions = [
            "org:read", "org:update", "folder:read", "folder:update", "folder:create", "folder:delete",
            "project:read", "project:update", "project:create", "project:transfer", "project:delete",
        ]
        try await IAMRoleDefinition(
            id: roleID, name: "mover", ownerType: .organization, ownerID: organizationID,
            cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: actions), actions: actions,
            managed: false
        ).save(on: fixture.app.db)
        try await PolicySetVersionService.bump(reason: "test mover", on: fixture.app.db)
        await fixture.app.announcePolicySetChange()
        try await builder.addUserToOrganization(
            user: user, organization: fixture.organization, role: roleID.uuidString)
        return try await user.generateAPIKey(on: fixture.app.db)
    }

    /// Returns once another connection waits for a row that this transaction holds.
    private func waitForSomebodyBlocked(by sql: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while try await sql.raw(
            """
            SELECT count(*)::int AS count FROM pg_locks WHERE NOT granted
            AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
            """
        ).first(decodingColumn: "count", as: Int.self) == 0 {
            try #require(ContinuousClock.now < deadline, "Nobody waited for the row")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Locking and unlocking take the label permission at that place, and everyone in it sees the lock")
    func managingLocks() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.lock("class", as: fixture.projectAdmin).status == .forbidden)
            #expect(try await fixture.lock("no spaces\n").status == .badRequest)
            let lock = try await fixture.lock("class").content.decode(LabelLockResponse.self)
            #expect(lock.key == "class" && lock.canManage && lock.place.name == "Access Org")
            #expect(try await fixture.lock("class").status == .conflict)
            // The same key can be locked further down too.
            #expect(try await fixture.lock("class", inFolder: true).status == .created)

            let seen = try await fixture.get(fixture.locksPath, as: fixture.projectAdmin)
                .content.decode(LabelLockListResponse.self).items
            #expect(seen.contains { $0.id == lock.id && !$0.canManage })

            let builder = TestDataBuilder(db: fixture.app.db)
            let outsider = try await builder.createUser(username: "access-outsider", email: "outsider@example.com")
            let other = try await builder.createOrganization(name: "Other Org")
            try await builder.addUserToOrganization(user: outsider, organization: other, role: "admin")
            let outsiderToken = try await outsider.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.get(fixture.locksPath, as: outsiderToken).status == .forbidden)
            let foreign = "/api/organizations/\(try other.requireID())/label-locks"
            #expect(
                try await fixture.send(
                    .DELETE, "\(foreign)/\(lock.id)", as: outsiderToken, nil as Body?
                ).status == .notFound)
            #expect(
                try await fixture.send(
                    .POST, foreign, as: outsiderToken,
                    CreateLabelLockRequest(key: "class", folderId: try fixture.folder.requireID())
                ).status == .notFound)

            let path = "\(try fixture.locksPath)/\(lock.id)"
            #expect(try await fixture.send(.DELETE, path, as: fixture.projectAdmin, nil as Body?).status == .forbidden)
            #expect(try await fixture.send(.DELETE, path, as: fixture.admin, nil as Body?).status == .noContent)
            expectLocked(
                try await fixture.setLabels(["class": "prod"], ofVMAs: fixture.projectAdmin),
                "class", at: "the folder 'Platform'")
        }
    }

    // MARK: - Guardrails

    @Test("A guardrail locks the label keys it reads, unless its author decides otherwise")
    func guardrailLocksItsKeys() async throws {
        try await withFixture { fixture in
            func locked(_ response: TestingHTTPResponse) throws -> [String] {
                #expect(response.status == .created, "\(response.body.string)")
                return try response.content.decode(GuardrailController.GuardrailWriteResponse.self).lockedLabelKeys
            }
            let organization = try fixture.organizationNode
            #expect(try await locked(fixture.forbid("vm:delete", in: organization, when: Self.isScratch)) == ["class"])
            // Locked above already.
            #expect(try await locked(fixture.forbid("vm:start", in: fixture.folderNode, when: Self.isScratch)) == [])
            let tier = #"resource.hasTag("tier")"#
            #expect(
                try await locked(fixture.forbid("vm:stop", in: organization, when: tier, lockLabelKeys: [])) == [])
            #expect(
                try await locked(
                    fixture.forbid("vm:restart", in: organization, when: tier, lockLabelKeys: ["tier", "team"]))
                    == ["team", "tier"])
            // A key can't be locked at a project, so there nothing is, and asking for it is an error.
            let zone = #"resource.hasTag("zone")"#
            #expect(try await locked(fixture.forbid("vm:stop", in: fixture.projectNode, when: zone)) == [])
            #expect(
                try await fixture.forbid("vm:stop", in: fixture.projectNode, when: zone, lockLabelKeys: ["zone"])
                    .status == .badRequest)

            let keys = try await LabelKeyLock.query(on: fixture.app.db).sort(\.$key).all().map(\.key)
            #expect(keys == ["class", "team", "tier"])
        }
    }

    private struct Policy: Content {
        var name: String?
        var effect: AccessPolicyEffect?
        var permissions: [String]?
        var everyone: Bool?
        var who: [AccessPolicyController.Name]?
        var `where`: [IAMNode]?
        var when: String?
        var lockLabelKeys: [String]?
        var revision: Int?

        static func block(_ name: String, at places: [IAMNode], when: String, lock: [String]? = nil) -> Policy {
            Policy(
                name: name, effect: .block, permissions: ["vm:delete"], everyone: true, where: places, when: when,
                lockLabelKeys: lock)
        }
    }

    /// What the policy API answers, as far as locks go.
    private struct SavedPolicy: Decodable {
        let id: UUID?
        let revision: Int?
        let lockedLabelKeys: [String]?
    }

    @Test("A blocking policy locks the label keys that its condition newly reads, where it applies")
    func policyLocksItsKeys() async throws {
        try await withFixture { fixture in
            func save(
                _ policy: Policy, _ method: HTTPMethod = .POST, _ path: String = "", as token: String? = nil,
                expecting status: HTTPStatus = .created
            ) async throws -> SavedPolicy? {
                let response = try await fixture.send(
                    method, "/api/policies\(path)", as: token ?? fixture.admin, policy)
                #expect(response.status == status, "\(response.body.string)")
                return response.status.code < 300 ? try response.content.decode(SavedPolicy.self) : nil
            }
            /// Each lock as its place and key.
            func locks() async throws -> Set<String> {
                let locks = try await LabelKeyLock.query(on: fixture.app.db).all()
                return try Set(
                    locks.map { "\(try $0.place == fixture.folderNode ? "folder" : "organization") \($0.key)" })
            }
            let (organization, folder, project) = try (
                fixture.organizationNode, fixture.folderNode, fixture.projectNode
            )

            // A preview tells, and locks nothing.
            let scratch = Policy.block("no-deletes", at: [folder], when: "!(\(Self.isScratch))")
            #expect(try await save(scratch, .POST, "/preview", expecting: .ok)?.lockedLabelKeys == ["class"])
            #expect(try await locks().isEmpty)

            // Before, a project admin could take the VM out of the block.
            #expect(try await fixture.setLabels(["class": "prod"], ofVMAs: fixture.projectAdmin).status == .ok)
            let saved = try #require(try await save(scratch))
            #expect(saved.lockedLabelKeys == ["class"])
            #expect(try await locks() == ["folder class"])
            expectLocked(
                try await fixture.setLabels(["class": "scratch"], ofVMAs: fixture.projectAdmin), "class",
                at: "the folder 'Platform'")

            // An edit locks what it adds: a key, and then a place.
            let id = try #require(saved.id)
            var edit = Policy(when: #"!resource.hasTag("class") || resource.hasTag("tier")"#, revision: saved.revision)
            let edited = try #require(try await save(edit, .PATCH, "/\(id)", expecting: .ok))
            #expect(edited.lockedLabelKeys == ["tier"])
            edit = Policy(where: [folder, organization], revision: edited.revision)
            let moved = try #require(try await save(edit, .PATCH, "/\(id)", expecting: .ok))
            #expect(moved.lockedLabelKeys == ["class", "tier"])
            #expect(
                try await locks() == ["folder class", "folder tier", "organization class", "organization tier"])
            // What was unlocked since stays so.
            try await LabelKeyLock.query(on: fixture.app.db).delete()
            edit = Policy(name: "renamed", revision: moved.revision)
            #expect(try #require(try await save(edit, .PATCH, "/\(id)", expecting: .ok)).lockedLabelKeys == nil)
            #expect(try await locks().isEmpty)

            // The author decides, also for an allow, which locks nothing by itself.
            _ = try await save(.block("open", at: [folder], when: Self.isScratch, lock: []))
            #expect(try await locks().isEmpty)
            let admin = try #require(
                try await User.query(on: fixture.app.db).filter(\.$username == "access-admin").first())
            var allow = Policy(
                name: "scratch-deletes", effect: .allow, permissions: ["vm:delete"],
                who: [.init(type: .user, id: try admin.requireID())], where: [folder], when: Self.isScratch)
            #expect(try #require(try await save(allow)).lockedLabelKeys == nil)
            #expect(try await locks().isEmpty)
            (allow.name, allow.lockLabelKeys) = ("chosen", ["team"])
            #expect(try #require(try await save(allow)).lockedLabelKeys == ["team"])
            #expect(try await locks() == ["folder team"])

            // No key can be locked at a project, so nothing is, and asking for it is refused.
            _ = try await save(.block("in-project", at: [project], when: Self.isScratch), as: fixture.projectAdmin)
            _ = try await save(
                .block("asked", at: [project], when: Self.isScratch, lock: ["class"]), expecting: .badRequest)
            #expect(try await locks() == ["folder team"])
        }
    }

    @Test("Whoever sets policies without managing labels has to leave the keys of a block open")
    func policyWithoutLabelPermission() async throws {
        try await withFixture { fixture in
            let folder = try fixture.folderNode
            let author = try #require(
                try await User.query(on: fixture.app.db).filter(\.$username == "access-project-admin").first())
            let grant = Policy(
                name: "rule-authors", effect: .allow, permissions: ["iam:setPolicy", "iam:readPolicy"],
                who: [.init(type: .user, id: try author.requireID())], where: [folder])
            #expect(try await fixture.send(.POST, "/api/policies", as: fixture.admin, grant).status == .created)

            var block = Policy.block("no-deletes", at: [folder], when: Self.isScratch)
            for path in ["/api/policies/preview", "/api/policies"] {
                let refused = try await fixture.send(.POST, path, as: fixture.projectAdmin, block)
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("'label:manage' where it applies"))
            }
            #expect(try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "no-deletes").count() == 0)

            block.lockLabelKeys = []
            #expect(
                try await fixture.send(.POST, "/api/policies", as: fixture.projectAdmin, block).status == .created)
            #expect(try await LabelKeyLock.query(on: fixture.app.db).count() == 0)

            // A key that is locked above already takes nothing more.
            #expect(try await fixture.lock("class").status == .created)
            block = .block("locked-above", at: [folder], when: Self.isScratch)
            #expect(
                try await fixture.send(.POST, "/api/policies", as: fixture.projectAdmin, block).status == .created)
            #expect(try await LabelKeyLock.query(on: fixture.app.db).count() == 1)
        }
    }

    @Test(
        "An allow locks its keys only for what a system administrator alone can allow",
        arguments: [
            (AccessPolicyEffect.block, "vm:delete", true), (.allow, "vm:delete", false),
            (.allow, "network:announce", true), (.allow, "admin", false),
        ])
    func policiesThatLock(_ effect: AccessPolicyEffect, _ permission: String, locks: Bool) {
        let draft = AccessPolicyDraft(
            name: "it", effect: effect, permissions: [permission], everyone: false, names: .init(),
            condition: Self.isScratch)
        let place = IAMNode(type: .organization, id: UUID())
        #expect(draft.labelKeysToLock(at: place) == (locks ? ["class"] : []))
    }

    @Test("The keys to lock are read off the resource and the requested labels, not off people or notes")
    func keysInAText() throws {
        let text = #"""
            // resource.hasTag("comment")
            forbid(principal, action == Action::"vm:create", resource in Folder::"f")
            when { resource.hasTag("class") && resource.getTag("class").contains("prod") }
            unless {
                principal.hasTag("team") && context has newLabels
                && context.newLabels.hasTag("owner") && "hasTag" != "tier"
            };
            """#
        #expect(try CedarAuthoredPolicyInspector.labelKeys(cedarText: text) == ["class", "owner"])
        #expect(try CedarAuthoredPolicyInspector.labelKeys(condition: Self.isScratch) == ["class"])
        #expect(try CedarAuthoredPolicyInspector.labelKeys(condition: "true").isEmpty)
    }

    @Test("Changing a guardrail locks only the keys that it newly reads")
    func editedGuardrailLocksNewKeys() async throws {
        try await withFixture { fixture in
            let node = try fixture.organizationNode
            let written = try await fixture.forbid("vm:delete", in: node, when: Self.isScratch, lockLabelKeys: [])
            let guardrail = try written.content.decode(GuardrailController.GuardrailWriteResponse.self).guardrail
            #expect(guardrail.labelKeys == ["class"])

            func update(_ condition: String) async throws -> [String] {
                let text = """
                    forbid(principal, action == Action::"vm:delete", resource in \(node.cedarUID.cedarLiteral))
                    when { \(condition) };
                    """
                let response = try await fixture.send(
                    .PATCH, "/api/iam/guardrails/\(guardrail.id)", as: fixture.admin, ["cedarText": text])
                #expect(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(GuardrailController.GuardrailWriteResponse.self).lockedLabelKeys
            }
            // Its author chose not to lock `class`, and that stays so.
            #expect(try await update("\(Self.isScratch) && resource.hasTag(\"tier\")") == ["tier"])
            #expect(try await update(Self.isScratch) == [])
        }
    }

    // MARK: - Help for whoever sets labels

    @Test("Suggested keys come with their locks and whether a rule reads them")
    func markedKeys() async throws {
        try await withFixture { fixture in
            _ = try await fixture.setLabels(["team": "web"], ofVMAs: fixture.admin)
            _ = try await fixture.forbid(
                "vm:delete", in: fixture.organizationNode, when: Self.isScratch, lockLabelKeys: [])
            #expect(try await fixture.lock("zone", inFolder: true).status == .created)

            func keys(_ path: String, as token: String) async throws -> [LabelKeyResponse] {
                let response = try await fixture.get(path, as: token)
                #expect(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(LabelKeyListResponse.self).items
            }
            let inProject = try await keys("\(fixture.projectPath)/label-keys", as: fixture.projectAdmin)
            #expect(inProject.map(\.key) == ["class", "zone", "team"])
            #expect(inProject.map(\.usedInRules) == [true, false, false])
            #expect(inProject.map { $0.locks.map(\.place.name) } == [[], ["Platform"], []])
            #expect(inProject.flatMap(\.locks).allSatisfy { !$0.canManage })

            // The folder's lock says nothing about the rest of the organization.
            let organizationKeys = "/api/organizations/\(try fixture.organization.requireID())/label-keys"
            #expect(try await keys(organizationKeys, as: fixture.admin).map(\.key) == ["class", "team"])
            let inFolder = try await keys(
                "\(organizationKeys)?folder_id=\(try fixture.folder.requireID())", as: fixture.admin)
            #expect(inFolder.map(\.key) == ["class", "zone", "team"])
        }
    }

    @Test("The resources without a label are counted by type")
    func coverage() async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            _ = try await builder.createVM(name: "web-2", project: fixture.project)
            _ = try await fixture.setLabels(["class": "prod"], ofVMAs: fixture.admin)

            func coverage(_ node: IAMNode, as token: String) async throws -> TestingHTTPResponse {
                try await fixture.get(
                    "/api/iam/label-coverage?nodeType=\(node.type.rawValue)&nodeId=\(node.id)&key=class", as: token)
            }
            for node in [try fixture.organizationNode, try fixture.folderNode, try fixture.projectNode] {
                let items = try await coverage(node, as: fixture.admin)
                    .content.decode(LabelCoverageResponse.self).items
                let machines = try #require(items.first { $0.resourceType == .virtualMachine })
                #expect(machines.total == 2 && machines.missing == 1)
                #expect(items.contains { $0.resourceType == .project } == (node.type != .project))
            }
            #expect(try await coverage(fixture.projectNode, as: fixture.projectAdmin).status == .ok)
            #expect(try await coverage(fixture.organizationNode, as: fixture.projectAdmin).status == .forbidden)
            #expect(try await coverage(fixture.vmNode, as: fixture.admin).status == .badRequest)
        }
    }
}
