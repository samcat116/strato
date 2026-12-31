import Testing
import Vapor
import Fluent
import VaporTesting
import AppTestSupport
@testable import App

@Suite("Group API Tests", .serialized, .postgresFixture)
final class GroupTests: BaseTestCase {

    private var groupsPath: String {
        get throws { try "/api/organizations/\(testOrganization.requireID())/groups" }
    }

    @Test("An admin creates, lists, updates and deletes groups, and can't create two of one name")
    func testGroupLifecycle() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let path = try groupsPath
            func create(_ name: String) async throws -> TestingHTTPResponse {
                try await app.send(
                    .POST, path, json: ["name": name, "description": "The \(name) group"], token: authToken)
            }

            let created = try await create("Group A")
            #expect(created.status == .ok)
            let group = try created.content.decode(GroupResponse.self)
            #expect(group.name == "Group A")
            #expect(group.description == "The Group A group")
            #expect(group.organizationId == testOrganization.id)
            #expect(group.memberCount == 0)

            #expect(try await create("Group A").status == .conflict)
            #expect(try await create("Group B").status == .ok)

            let list = try await app.send(.GET, path, token: authToken)
            #expect(list.status == .ok)
            let names = try list.content.decode([GroupResponse].self).map(\.name)
            #expect(names.count == 2 && Set(names) == ["Group A", "Group B"])

            let groupID = try #require(group.id)
            let update = try await app.send(
                .PUT, "\(path)/\(groupID)", json: ["name": "Updated Name", "description": "Updated description"],
                token: authToken)
            #expect(update.status == .ok)
            let updated = try update.content.decode(GroupResponse.self)
            #expect(updated.name == "Updated Name")
            #expect(updated.description == "Updated description")

            #expect(try await app.send(.DELETE, "\(path)/\(groupID)", token: authToken).status == .noContent)
            #expect(try await Group.query(on: app.db).all().map(\.name) == ["Group B"])
        }
    }

    @Test("Create group without admin access fails")
    func testCreateGroupWithoutAdminAccess() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)

            // A bare member with no admin binding, so the Cedar evaluator
            // denies group creation.
            let member = try await createMember("memberuser", on: app.db)
            let memberToken = try await member.generateAPIKey(on: app.db)

            let response = try await app.send(
                .POST, try groupsPath, json: ["name": "Unauthorized Group", "description": "Should fail"],
                token: memberToken)
            #expect(response.status == .forbidden)
        }
    }

    @Test("An admin adds members to a group and removes them")
    func testGroupMembers() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)

            let group = Group(
                name: "Member Test Group",
                description: "Group for membership testing",
                organizationID: testOrganization.id!
            )
            try await group.save(on: app.db)
            let path = try "\(groupsPath)/\(group.requireID())/members"
            let first = try await createMember("user1", on: app.db).requireID()
            let second = try await createMember("user2", on: app.db).requireID()
            func members() async throws -> Set<UUID> {
                let rows = try await UserGroup.query(on: app.db).filter(\.$group.$id == group.requireID()).all()
                return Set(rows.map(\.$user.id))
            }

            let added = try await app.send(
                .POST, path, json: ["userIds": [first.uuidString, second.uuidString]], token: authToken)
            #expect(added.status == .ok)
            #expect(try await members() == [first, second])

            #expect(try await app.send(.DELETE, "\(path)/\(first)", token: authToken).status == .ok)
            #expect(try await members() == [second])
        }
    }

    private func createMember(_ username: String, on db: Database) async throws -> User {
        let user = User(username: username, email: "\(username)@example.com", displayName: username)
        try await user.save(on: db)
        try await UserOrganization(userID: user.requireID(), organizationID: testOrganization.requireID())
            .save(on: db)
        return user
    }
}
