import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// STR-583: someone from another organization who is an editor of a project
/// creates and lists VMs and sandboxes there, whichever organization they have
/// selected. The role on the project decides, and it reaches nothing else.
@Suite("External Project Editor", .serialized, .postgresFixture)
struct ExternalProjectEditorTests {
    /// Which organization the external user has selected in the web interface.
    enum Selection: CaseIterable {
        case own
        case none
    }

    private struct Fixture {
        let app: Application
        let project: Project
        let otherProject: Project
        let image: Image
        let editorToken: String
        /// Same organization and selection as the editor, with no role on the
        /// project.
        let outsiderToken: String

        func createVM(named name: String, in project: Project, token: String) async throws -> HTTPStatus {
            try await post(
                "/api/vms",
                [
                    "name": name, "imageId": try image.requireID().uuidString,
                    "projectId": try project.requireID().uuidString, "networkName": "default",
                ], token: token)
        }

        func createSandbox(named name: String, in project: Project, token: String) async throws -> HTTPStatus {
            try await post(
                "/api/sandboxes",
                [
                    "name": name, "image": "ghcr.io/acme/worker:v1",
                    "projectId": try project.requireID().uuidString,
                ], token: token)
        }

        private func post(_ path: String, _ body: [String: String], token: String) async throws -> HTTPStatus {
            var status = HTTPStatus.internalServerError
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(body)
            } afterResponse: { res in
                status = res.status
                if res.status.code >= 400 { app.logger.info("\(path): \(res.body.string)") }
            }
            return status
        }

        private struct NamedPage: Content {
            struct Item: Content { let name: String }
            let items: [Item]
        }

        func names(at path: String, token: String) async throws -> [String] {
            var names: [String] = []
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok, "\(path): \(res.body.string)")
                names = try res.content.decode(NamedPage.self).items.map(\.name).sorted()
            }
            return names
        }
    }

    private func withFixture(
        _ selection: Selection, _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withProjectApp(prefix: "external") { app, builder, home in
            let otherProject = try await builder.createProject(
                name: "Other Home Project", description: "d", organization: home.organization)
            for project in [home.project, otherProject] {
                _ = try await builder.createNetwork(project: project)
                _ = try await builder.createVM(name: "home-vm-\(project.name)", project: project)
            }
            let ownOrganization = try await builder.createOrganization(name: "External Organization")

            func externalUser(_ name: String) async throws -> User {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: ownOrganization, role: "member")
                user.currentOrganizationId = selection == .own ? ownOrganization.id : nil
                try await user.save(on: app.db)
                return user
            }
            let editor = try await externalUser("external-editor")
            try await RoleBindingService.grant(
                principalType: .user, principalID: try editor.requireID(), role: .editor,
                nodeType: .project, nodeID: try home.project.requireID(), createdBy: nil, on: app.db)
            let outsider = try await externalUser("external-outsider")

            try await test(
                Fixture(
                    app: app, project: home.project, otherProject: otherProject,
                    image: try await builder.createImage(project: home.project, uploadedBy: home.user),
                    editorToken: try await editor.generateAPIKey(on: app.db),
                    outsiderToken: try await outsider.generateAPIKey(on: app.db)))
        }
    }

    @Test("An external editor creates and lists VMs and sandboxes in their project", arguments: Selection.allCases)
    func editorCreatesAndLists(selection: Selection) async throws {
        try await withFixture(selection) { (fixture: Fixture) async throws in
            let token = fixture.editorToken
            #expect(try await fixture.createVM(named: "ext-vm", in: fixture.project, token: token) == .accepted)
            #expect(try await fixture.createSandbox(named: "ext-sb", in: fixture.project, token: token) == .accepted)

            #expect(
                try await fixture.names(at: "/api/vms", token: token)
                    == ["ext-vm", "home-vm-\(fixture.project.name)"].sorted())
            #expect(try await fixture.names(at: "/api/sandboxes", token: token) == ["ext-sb"])
        }
    }

    @Test("The role reaches no other project of that organization", arguments: Selection.allCases)
    func editorIsRefusedElsewhere(selection: Selection) async throws {
        try await withFixture(selection) { (fixture: Fixture) async throws in
            let token = fixture.editorToken
            #expect(try await fixture.createVM(named: "no-vm", in: fixture.otherProject, token: token) == .forbidden)
            #expect(
                try await fixture.createSandbox(named: "no-sb", in: fixture.otherProject, token: token) == .forbidden)
        }
    }

    @Test("Someone without a role creates and sees nothing there", arguments: Selection.allCases)
    func outsiderReachesNothing(selection: Selection) async throws {
        try await withFixture(selection) { (fixture: Fixture) async throws in
            #expect(
                try await fixture.createSandbox(named: "sb", in: fixture.project, token: fixture.editorToken)
                    == .accepted)

            let token = fixture.outsiderToken
            #expect(try await fixture.createVM(named: "no-vm", in: fixture.project, token: token) == .forbidden)
            #expect(try await fixture.createSandbox(named: "no-sb", in: fixture.project, token: token) == .forbidden)
            #expect(try await fixture.names(at: "/api/vms", token: token).isEmpty)
            #expect(try await fixture.names(at: "/api/sandboxes", token: token).isEmpty)
        }
    }
}
