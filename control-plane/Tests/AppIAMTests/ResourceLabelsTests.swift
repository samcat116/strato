import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Labels and annotations on organizations, folders, projects and VMs (STR-465).
///
/// Every scenario runs against all four types, because the point of the feature
/// is that they behave the same.
@Suite("Resource Labels", .serialized, .postgresFixture)
final class ResourceLabelsTests {

    enum Kind: String, CaseIterable {
        case organization, folder, project, vm
    }

    /// What every type returns, whatever else its body holds.
    private struct Metadata: Content, Equatable {
        var labels: [String: String]
        var annotations: [String: String]
    }

    private struct Created: Content {
        let id: UUID
    }

    private struct Body: Content {
        var name: String?
        var description: String?
        var labels: [String: String]?
        var annotations: [String: String]?
        // VM creation only.
        var imageId: UUID?
        var projectId: UUID?
        var networkId: UUID?
        var cpu: Int?
        var memory: Int64?
        var disk: Int64?
    }

    private struct Fixture {
        let app: Application
        let organization: Organization
        let folder: OrganizationalUnit
        let project: Project
        let vm: VM
        let admin: String
        let editor: String
        let updater: String

        /// A caller who may update this type but not its labels. The built-in
        /// editor updates projects and VMs; organizations and folders are for
        /// admins, so there it takes a custom role.
        func labelless(_ kind: Kind) -> String {
            switch kind {
            case .organization, .folder: updater
            case .project, .vm: editor
            }
        }

        func path(_ kind: Kind) throws -> String {
            let organizationPath = "/api/organizations/\(try organization.requireID())"
            return switch kind {
            case .organization: organizationPath
            case .folder: "\(organizationPath)/ous/\(try folder.requireID())"
            case .project: "/api/projects/\(try project.requireID())"
            case .vm: "/api/vms/\(try vm.requireID())"
            }
        }

        func stored(_ kind: Kind) async throws -> any LabeledResource {
            switch kind {
            case .organization: try #require(await Organization.find(organization.id, on: app.db))
            case .folder: try #require(await OrganizationalUnit.find(folder.id, on: app.db))
            case .project: try #require(await Project.find(project.id, on: app.db))
            case .vm: try #require(await VM.find(vm.id, on: app.db))
            }
        }

        func description(_ kind: Kind) async throws -> String {
            switch try await stored(kind) {
            case let row as Organization: row.description
            case let row as OrganizationalUnit: row.description
            case let row as Project: row.description
            case let row as VM: row.description
            default: ""
            }
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Labels Org")
            let folder = try await builder.createOU(name: "Platform", description: "d", organization: organization)
            let project = try await builder.createProject(name: "Web", description: "d", ou: folder)
            let vm = try await builder.createVM(name: "web-1", project: project)

            var tokens: [String] = []
            let updaterID = UUID()
            let updates = ["org:read", "org:update", "folder:read", "folder:update"]
            try await IAMRoleDefinition(
                id: updaterID, name: "container-updater", ownerType: .organization,
                ownerID: try organization.requireID(),
                cedarText: RoleDescriptor.canonicalPermitText(id: updaterID, actions: updates),
                actions: updates, managed: false
            ).save(on: app.db)
            try await PolicySetVersionService.bump(reason: "test container updater", on: app.db)
            await app.announcePolicySetChange()

            for (name, role) in [("admin", "admin"), ("editor", "editor"), ("updater", updaterID.uuidString)] {
                let user = try await builder.createUser(username: "labels-\(name)", email: "labels-\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                user.currentOrganizationId = try organization.requireID()
                try await user.save(on: app.db)
                tokens.append(try await user.generateAPIKey(on: app.db))
            }
            let fixture = Fixture(
                app: app, organization: organization, folder: folder, project: project, vm: vm,
                admin: tokens[0], editor: tokens[1], updater: tokens[2])
            try await withLabelHistoryChecked(app) { try await test(fixture) }
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @discardableResult
    private func send(
        _ fixture: Fixture, _ method: HTTPMethod, _ path: String, as token: String, _ body: Body? = nil
    ) async throws -> TestingHTTPResponse {
        var result: TestingHTTPResponse?
        try await fixture.app.test(method, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let body { try req.content.encode(body) }
        } afterResponse: { response in
            result = response
        }
        return try #require(result)
    }

    // MARK: - Updating

    @Test(
        "An admin sets labels and annotations, omission keeps them, and an empty object clears them",
        arguments: Kind.allCases)
    func setKeepAndClear(kind: Kind) async throws {
        try await withFixture { fixture in
            let path = try fixture.path(kind)
            let expected = Metadata(labels: ["team": "web", "tier": "prod"], annotations: ["owner": "Kim"])

            let set = try await send(
                fixture, .PUT, path, as: fixture.admin,
                Body(labels: expected.labels, annotations: expected.annotations))
            #expect(set.status == .ok)
            #expect(try set.content.decode(Metadata.self) == expected)

            let kept = try await send(fixture, .PUT, path, as: fixture.admin, Body(description: "changed"))
            #expect(kept.status == .ok)
            let read = try await send(fixture, .GET, path, as: fixture.admin)
            #expect(try read.content.decode(Metadata.self) == expected)

            // One can be cleared without the other.
            let cleared = try await send(fixture, .PUT, path, as: fixture.admin, Body(labels: [:]))
            #expect(try cleared.content.decode(Metadata.self) == Metadata(labels: [:], annotations: ["owner": "Kim"]))
            try await send(fixture, .PUT, path, as: fixture.admin, Body(annotations: [:]))
            let empty = try await send(fixture, .GET, path, as: fixture.admin)
            #expect(try empty.content.decode(Metadata.self) == Metadata(labels: [:], annotations: [:]))
        }
    }

    @Test(
        "Someone who can update a resource changes its annotations but not its labels, and a refused request saves nothing",
        arguments: Kind.allCases)
    func editorCannotChangeLabels(kind: Kind) async throws {
        try await withFixture { fixture in
            let path = try fixture.path(kind)
            try await send(fixture, .PUT, path, as: fixture.admin, Body(description: "before", labels: ["team": "web"]))

            let annotated = try await send(
                fixture, .PUT, path, as: fixture.labelless(kind), Body(annotations: ["note": "mine"]))
            #expect(annotated.status == .ok)

            for labels in [["team": "db"], ["team": "web", "tier": "prod"], [:]] {
                let refused = try await send(
                    fixture, .PUT, path, as: fixture.labelless(kind),
                    Body(description: "after", labels: labels, annotations: ["note": "changed"]))
                #expect(refused.status == .forbidden)
            }
            let stored = try await fixture.stored(kind)
            #expect(stored.labels == ["team": "web"])
            #expect(stored.annotations == ["note": "mine"])
            #expect(try await fixture.description(kind) == "before")

            // Sending back the labels that are already there changes nothing, so
            // it needs no permission.
            let unchanged = try await send(
                fixture, .PUT, path, as: fixture.labelless(kind), Body(description: "after", labels: ["team": "web"]))
            #expect(unchanged.status == .ok)
            #expect(try await fixture.description(kind) == "after")
        }
    }

    @Test("Labels or annotations that break the shared rules are refused", arguments: Kind.allCases)
    func invalidMapsAreRefused(kind: Kind) async throws {
        try await withFixture { fixture in
            let path = try fixture.path(kind)
            for body in [Body(labels: ["": "x"]), Body(annotations: ["two\r\nlines": "x"])] {
                let response = try await send(fixture, .PUT, path, as: fixture.admin, body)
                #expect(response.status == .badRequest)
            }
        }
    }

    // MARK: - Finding

    @Test("Every list finds resources by their labels and annotations", arguments: Kind.allCases)
    func listsAreFiltered(kind: Kind) async throws {
        try await withFixture { fixture in
            let organization = try fixture.path(.organization)
            let folders = "\(organization)/ous"
            let folder = try fixture.path(.folder)
            let labels = Body(labels: metadataFilterLabels, annotations: metadataFilterAnnotations)
            var item = try fixture.path(kind)
            try await send(fixture, .PUT, item, as: fixture.admin, labels)
            var lists: [String]
            switch kind {
            case .organization: lists = ["/api/organizations"]
            case .folder: lists = [folders]
            case .project: lists = ["/api/projects", "\(organization)/projects", "\(folder)/projects"]
            case .vm: lists = ["/api/vms", "/api/vms?cursor="]
            }
            func check() async throws {
                let id = try #require(item.split(separator: "/").last.flatMap { UUID(uuidString: String($0)) })
                for list in lists {
                    try await expectMetadataFilters(fixture.app, list: list, find: id, as: fixture.admin)
                }
            }
            try await check()

            if kind == .organization {
                let system = try await TestDataBuilder(db: fixture.app.db).createUser(
                    username: "labels-system", email: "labels-system@example.com", isSystemAdmin: true)
                try await expectMetadataFilters(
                    fixture.app, list: "/api/organizations/all", find: fixture.organization.requireID(),
                    as: system.generateAPIKey(on: fixture.app.db))
            }
            if kind == .folder {
                var child = labels
                (child.name, child.description) = ("Child", "d")
                let created = try await send(fixture, .POST, "\(folder)/ous", as: fixture.admin, child)
                item = "\(folders)/\(try created.content.decode(Created.self).id)"
                lists = ["\(folder)/ous"]
                try await check()
            }
        }
    }

    // MARK: - Creating

    @Test("Setting labels on a new resource takes the label permission on its container", arguments: Kind.allCases)
    func createWithLabels(kind: Kind) async throws {
        try await withFixture { fixture in
            let organizationPath = try fixture.path(.organization)
            var body = Body(name: "Created", description: "d", labels: ["team": "web"], annotations: ["owner": "Kim"])
            let path: String
            let success: HTTPStatus
            switch kind {
            case .organization:
                (path, success) = ("/api/organizations", .ok)
            case .folder:
                (path, success) = ("\(organizationPath)/ous", .ok)
            case .project:
                (path, success) = ("\(try fixture.path(.folder))/projects", .ok)
            case .vm:
                let builder = TestDataBuilder(db: fixture.app.db)
                let user = try #require(await User.query(on: fixture.app.db).first())
                body.imageId = try await builder.createImage(project: fixture.project, uploadedBy: user).requireID()
                body.networkId = try await builder.createNetwork(project: fixture.project).requireID()
                body.projectId = try fixture.project.requireID()
                body.cpu = 1
                body.memory = 1 << 30
                body.disk = 10 << 30
                (path, success) = ("/api/vms", .accepted)
            }

            // Creating an organization makes its creator the admin, and only an
            // admin creates folders, so the refusal is about projects and VMs.
            if kind == .vm {
                let refused = try await send(fixture, .POST, path, as: fixture.editor, body)
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("label:manage"))
                #expect(try await VM.query(on: fixture.app.db).filter(\.$name == "Created").count() == 0)

                var unlabeled = body
                unlabeled.name = "Unlabeled"
                unlabeled.labels = [:]
                let accepted = try await send(fixture, .POST, path, as: fixture.editor, unlabeled)
                #expect(accepted.status == success)
            }
            if kind == .project {
                let refused = try await send(fixture, .POST, path, as: fixture.editor, body)
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("label:manage"))
                #expect(try await Project.query(on: fixture.app.db).filter(\.$name == "Created").count() == 0)

                var unlabeled = body
                unlabeled.name = "Unlabeled"
                unlabeled.labels = nil
                #expect(try await send(fixture, .POST, path, as: fixture.editor, unlabeled).status == success)
            }

            let created = try await send(fixture, .POST, path, as: fixture.admin, body)
            #expect(created.status == success)
            let expected = Metadata(labels: ["team": "web"], annotations: ["owner": "Kim"])
            switch kind {
            case .organization, .folder, .project:
                #expect(try created.content.decode(Metadata.self) == expected)
            case .vm:
                let row = try #require(
                    await VM.query(on: fixture.app.db).filter(\.$name == "Created").first())
                #expect(Metadata(labels: row.labels, annotations: row.annotations) == expected)
            }
        }
    }

    @Test("A key without label:manage cannot label the folder it creates")
    func restrictedKeyCannotLabelNewFolder() async throws {
        try await withFixture { fixture in
            let admin = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "labels-admin").first())
            let key = try await admin.generateAPIKey(
                on: fixture.app.db, name: "folders-only",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:read", "folder:read", "folder:create", "folder:update"],
                    nodeType: nil, nodeID: nil))
            for path in ["\(try fixture.path(.organization))/ous", "\(try fixture.path(.folder))/ous"] {
                let refused = try await send(
                    fixture, .POST, path, as: key, Body(name: "Nested", description: "d", labels: ["team": "web"]))
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("label:manage"))
                let plain = try await send(
                    fixture, .POST, path, as: key, Body(name: "Nested", description: "d", annotations: ["a": "b"]))
                #expect(plain.status == .ok)
            }
        }
    }

    // MARK: - Virtual machines

    @Test("A guest is sent its VM's annotations, never its labels")
    func guestSeesOnlyAnnotations() async throws {
        try await withFixture { fixture in
            let app = fixture.app
            let agentID = try await TestDataBuilder(db: app.db).registerAgent(
                on: app, named: "labels-agent", hostname: "labels-host",
                siteID: try await TestDataBuilder(db: app.db).placementSite(for: fixture.project).requireID(),
                organizationScope: .organization(try fixture.organization.requireID()))
            fixture.vm.hypervisorId = agentID
            try await fixture.vm.save(on: app.db)
            try await attachBootVolume(to: fixture.vm, on: agentID, using: app.db)
            let path = try fixture.path(.vm)
            let vmID = try fixture.vm.requireID()

            try await send(fixture, .PUT, path, as: fixture.admin, Body(labels: ["team": "web"]))
            #expect(try await VM.find(vmID, on: app.db)?.generation == fixture.vm.generation)

            try await send(fixture, .PUT, path, as: fixture.admin, Body(annotations: ["owner": "Kim"]))
            #expect(try await VM.find(vmID, on: app.db)?.generation == fixture.vm.generation + 1)
            // The same annotations again change nothing.
            try await send(fixture, .PUT, path, as: fixture.admin, Body(annotations: ["owner": "Kim"]))
            #expect(try await VM.find(vmID, on: app.db)?.generation == fixture.vm.generation + 1)

            let sync = try await app.desiredStateAssembler.assemble(agentId: agentID)
            let desired = try #require(sync.vms.values.first { $0.vmID == vmID.uuidString })
            #expect(desired.metadata.tags.values == ["owner": "Kim"])
        }
    }

    @Test("Clients can still use the old name 'tags' for a VM's annotations, but not both names")
    func tagsRemainAnAlias() async throws {
        struct Patch: Content {
            var tags: [String: String]?
            var annotations: [String: String]?
        }
        struct Response: Content {
            let tags: [String: String]
            let annotations: [String: String]
        }
        try await withFixture { fixture in
            func patch(_ body: Patch) async throws -> TestingHTTPResponse {
                var result: TestingHTTPResponse?
                try await fixture.app.test(.PATCH, try fixture.path(.vm)) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.editor)
                    try req.content.encode(body)
                } afterResponse: { response in
                    result = response
                }
                return try #require(result)
            }
            let renamed = try await patch(Patch(tags: ["role": "web"]))
            #expect(renamed.status == .ok)
            let body = try renamed.content.decode(Response.self)
            #expect(body.tags == ["role": "web"])
            #expect(body.annotations == ["role": "web"])

            let both = try await patch(Patch(tags: ["role": "db"], annotations: ["role": "db"]))
            #expect(both.status == .badRequest)
            #expect(try await fixture.stored(.vm).annotations == ["role": "web"])
        }
    }

    // MARK: - Rules

    @Test("Labels and annotations hold at most 64 one-line keys")
    func validationRules() throws {
        let full = Dictionary(uniqueKeysWithValues: (0..<Validate.maxLabels).map { ("key-\($0)", "v") })
        try Validate.labels(full, "labels")
        try Validate.labels(nil, "labels")
        try Validate.labels(["multi": "line\nvalue"], "labels")

        for invalid in [
            full.merging(["one-more": "v"]) { a, _ in a },
            ["": "v"], ["a\nb": "v"], ["a\rb": "v"], ["a\r\nb": "v"], ["a\0b": "v"], ["a": "v\0"],
            [String(repeating: "k", count: Validate.nameLength + 1): "v"],
            ["a": String(repeating: "v", count: Validate.textLength + 1)],
        ] {
            let error = #expect(throws: Abort.self) { try Validate.labels(invalid, "labels") }
            #expect(error?.status == .badRequest)
        }
    }

    @Test("Of the built-in roles, only admin can change labels")
    func onlyAdminHoldsLabelAction() {
        for role in IAMRole.allCases {
            #expect(
                IAMRoleRegistry.actions(for: role).contains(IAMRoleRegistry.labelAction) == (role == .admin))
        }
    }
}
