import Testing
import Vapor
import Fluent
import VaporTesting
import AppTestSupport
@testable import App

@Suite("Organizational Unit API Tests", .serialized, .postgresFixture)
final class OrganizationalUnitTests {

    // Helper to run tests with fresh app and test data
    func withOUTestApp(_ test: (Application, User, Organization, String) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            // Create test user and organization
            let testUser = User(
                username: "testuser",
                email: "test@example.com",
                displayName: "Test User"
            )
            try await testUser.save(on: app.db)

            let testOrganization = Organization(
                name: "Test Organization",
                description: "Test organization for unit tests"
            )
            try await testOrganization.save(on: app.db)

            // Add user to organization as admin
            let userOrg = UserOrganization(
                userID: testUser.id!,
                organizationID: testOrganization.id!
            )
            try await userOrg.save(on: app.db)

            // The admin role binding the API/backfill would have written
            // alongside the membership row — the Cedar evaluator (#482)
            // answers from `role_bindings`.
            try await RoleBindingService.grant(
                principalType: .user, principalID: testUser.id!, role: .admin,
                nodeType: .organization, nodeID: testOrganization.id!, createdBy: nil, on: app.db)

            let authToken = try await testUser.generateAPIKey(on: app.db)

            try await test(app, testUser, testOrganization, authToken)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    // MARK: - Create OU Tests

    @Test("Folders are created at the top level and nested, and a name is taken once per scope")
    func testCreateOU() async throws {
        try await withOUTestApp { app, _, organization, authToken in
            func create(
                _ name: String, under parentID: UUID? = nil
            ) async throws -> (status: HTTPStatus, folder: OrganizationalUnitResponse?) {
                var result: (HTTPStatus, OrganizationalUnitResponse?) = (.internalServerError, nil)
                try await app.test(.POST, "/api/organizations/\(organization.id!)/ous") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                    try req.content.encode(
                        CreateOrganizationalUnitRequest(
                            name: name, description: "\(name) folder", parentOuId: parentID))
                } afterResponse: { res in
                    result = (
                        res.status,
                        res.status == .ok ? try res.content.decode(OrganizationalUnitResponse.self) : nil
                    )
                }
                return result
            }

            let top = try #require(try await create("Engineering").folder)
            #expect(top.name == "Engineering")
            #expect(top.description == "Engineering folder")
            #expect(top.organizationId == organization.id)
            #expect(top.parentOuId == nil)
            #expect(top.depth == 0)

            let nested = try #require(try await create("Backend", under: top.id).folder)
            #expect(nested.name == "Backend")
            #expect(nested.parentOuId == top.id)
            #expect(nested.depth == 1)

            #expect(try await create("Engineering").status == .conflict)
        }
    }

    // MARK: - Move OU Tests

    @Test("Moving a folder rewrites the paths of every folder and project beneath it")
    func testMoveOURewritesProjectPaths() async throws {
        try await withOUTestApp { app, testUser, testOrganization, authToken in
            let builder = TestDataBuilder(db: app.db)

            // engineering > platform > deep, with a project on `platform` and one
            // on `deep`, then move `platform` under `research` (issue #871).
            let engineering = try await builder.createOU(
                name: "engineering", description: "", organization: testOrganization)
            let research = try await builder.createOU(
                name: "research", description: "", organization: testOrganization)
            let platform = try await builder.createOU(
                name: "platform", description: "", organization: testOrganization, parentOU: engineering)
            let deep = try await builder.createOU(
                name: "deep", description: "", organization: testOrganization, parentOU: platform)

            let direct = try await builder.createProject(name: "direct", description: "", ou: platform)
            let infra = try await builder.createProject(name: "infra", description: "", ou: deep)
            #expect(direct.path.contains(engineering.id!.uuidString))
            #expect(infra.path.contains(engineering.id!.uuidString))

            try await app.test(.POST, "/api/organizations/\(testOrganization.id!)/ous/\(platform.id!)/move") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(MoveOrganizationalUnitRequest(newParentOuId: research.id))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(OrganizationalUnitResponse.self)
                #expect(response.parentOuId == research.id)
                #expect(response.path == "\(research.path)/\(platform.id!.uuidString)")
            }

            let movedPlatform = try #require(try await OrganizationalUnit.find(platform.id!, on: app.db))
            let movedDeep = try #require(try await OrganizationalUnit.find(deep.id!, on: app.db))
            let movedDirect = try #require(try await Project.find(direct.id!, on: app.db))
            let movedInfra = try #require(try await Project.find(infra.id!, on: app.db))

            // Every project path extends its parent folder's, and nothing below
            // the moved subtree still names the folder it left.
            #expect(movedDirect.path == "\(movedPlatform.path)/\(direct.id!.uuidString)")
            #expect(movedInfra.path == "\(movedDeep.path)/\(infra.id!.uuidString)")
            #expect(!movedDirect.path.contains(engineering.id!.uuidString))
            #expect(!movedInfra.path.contains(engineering.id!.uuidString))
            #expect(movedInfra.path.contains(research.id!.uuidString))
            #expect(movedPlatform.path == "\(research.path)/\(platform.id!.uuidString)")
            #expect(movedDeep.path == "\(movedPlatform.path)/\(deep.id!.uuidString)")
            #expect(movedPlatform.depth == 1)
            #expect(movedDeep.depth == 2)

            // The subtree is found under its new parent and no longer under the old one.
            #expect(try await Set(research.descendants(on: app.db).map(\.id)) == [platform.id, deep.id])
            #expect(try await engineering.descendants(on: app.db).isEmpty)

            // ...and the validator agrees the tree is consistent afterwards.
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)

            // Move it again, this time to the top level: the depth shift is what
            // the descendants' rewrite derives rather than re-walking for.
            try await app.test(.POST, "/api/organizations/\(testOrganization.id!)/ous/\(platform.id!)/move") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(MoveOrganizationalUnitRequest(newParentOuId: nil))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let rootPlatform = try #require(try await OrganizationalUnit.find(platform.id!, on: app.db))
            let rootDeep = try #require(try await OrganizationalUnit.find(deep.id!, on: app.db))
            #expect(rootPlatform.depth == 0)
            #expect(rootDeep.depth == 1)
            #expect(rootPlatform.path == "/\(testOrganization.id!.uuidString)/\(platform.id!.uuidString)")
            #expect(rootDeep.path == "\(rootPlatform.path)/\(deep.id!.uuidString)")
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)
        }
    }

    // MARK: - Update OU Tests

    @Test("Update OU details")
    func testUpdateOU() async throws {
        try await withOUTestApp { app, testUser, testOrganization, authToken in
            let ou = OrganizationalUnit(
                name: "Original Name",
                description: "Original description",
                organizationID: testOrganization.id!,
                path: "",
                depth: 0
            )
            try await ou.save(on: app.db)

            try await app.test(.PUT, "/api/organizations/\(testOrganization.id!)/ous/\(ou.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    UpdateOrganizationalUnitRequest(
                        name: "Updated Name",
                        description: "Updated description"
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(OrganizationalUnitResponse.self)
                #expect(response.name == "Updated Name")
                #expect(response.description == "Updated description")
            }
        }
    }

    // MARK: - Delete OU Tests

    @Test("A folder is deleted once nothing is under it")
    func testDeleteOU() async throws {
        try await withOUTestApp { app, _, organization, authToken in
            let builder = TestDataBuilder(db: app.db)
            let parent = try await builder.createOU(name: "Parent", description: "d", organization: organization)
            let child = try await builder.createOU(
                name: "Child", description: "d", organization: organization, parentOU: parent)

            let steps: [(OrganizationalUnit, HTTPStatus)] = [
                (parent, .conflict), (child, .noContent), (parent, .noContent),
            ]
            for (folder, expected) in steps {
                try await app.test(.DELETE, "/api/organizations/\(organization.id!)/ous/\(folder.id!)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                } afterResponse: { res in
                    #expect(res.status == expected, "\(folder.name)")
                }
                let remains = try await OrganizationalUnit.find(folder.id, on: app.db) != nil
                #expect(remains == (expected == .conflict), "\(folder.name)")
            }
        }
    }
}
