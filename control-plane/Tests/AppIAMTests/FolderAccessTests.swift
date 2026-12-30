import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// Access to a folder (STR-109).
@Suite("Folder Access Tests", .serialized, .postgresFixture)
struct FolderAccessTests {
    @Test("Access to a folder reaches the projects beneath it and stops at the sibling folder")
    func reachesDownAndContains() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Folders")
            let person = try await builder.createUser(username: "fay", email: "fay@example.com")
            try await builder.addUserToOrganization(user: person, organization: org, role: "member")
            let engineering = try await builder.createOU(name: "engineering", description: "d", organization: org)
            let research = try await builder.createOU(name: "research", description: "d", organization: org)
            let inside = try await builder.createProject(name: "web-prod", description: "d", ou: engineering)
            let beside = try await builder.createProject(name: "lab", description: "d", ou: research)
            try await RoleBindingService.grant(
                principalType: .user, principalID: person.requireID(), role: .viewer,
                nodeType: .organizationalUnit, nodeID: engineering.requireID(), createdBy: nil, on: app.db)

            let token = try await person.generateAPIKey(on: app.db)
            func read(_ project: Project) async throws -> HTTPStatus {
                try await app.send(.GET, "/api/projects/\(project.requireID())", json: nil, token: token).status
            }
            #expect(try await read(inside) == .ok)
            #expect([.forbidden, .notFound].contains(try await read(beside)))
        }
    }

    @Test("Deleting a folder takes the access to it along")
    func deletingFolder() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Folders")
            let admin = try await builder.createUser(username: "ada", email: "ada@example.com")
            try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")
            let person = try await builder.createUser(username: "fay", email: "fay@example.com")
            let folder = try await builder.createOU(name: "empty", description: "d", organization: org)
            try await RoleBindingService.grant(
                principalType: .user, principalID: person.requireID(), role: .admin,
                nodeType: .organizationalUnit, nodeID: folder.requireID(), createdBy: nil, on: app.db)

            let path = "/api/organizations/\(try org.requireID())/ous/\(try folder.requireID())"
            let deleted = try await app.send(.DELETE, path, json: nil, token: admin.generateAPIKey(on: app.db))
            #expect(deleted.status == .noContent, "\(deleted.body.string)")
            #expect(try await RoleBinding.query(on: app.db).filter(\.$nodeID == folder.requireID()).count() == 0)
        }
    }
}
