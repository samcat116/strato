import Testing
import Foundation
import Vapor
import Fluent
import VaporTesting
import SwiftSCIM
import AppTestSupport
@testable import App

/// Tests for SCIM search/filter handling.
///
/// These exercise the `co`/`sw`/`ew`/`eq` operators through the real
/// `UserSCIMHandler`/`GroupSCIMHandler` search paths, asserting on
/// case-insensitive matching semantics.
@Suite("SCIM Filter Tests", .serialized, .postgresFixture)
final class SCIMFilterTests: BaseTestCase {

    // MARK: - Helpers

    private func makeContext() -> SCIMRequestContext {
        SCIMRequestContext(
            auth: .anonymous,
            baseURL: URL(string: "http://localhost:8080/scim/v2")!,
            request: SCIMRequest(method: .GET, path: "/Users")
        )
    }

    private func userQuery(_ filter: SCIMFilterExpression) -> SCIMServerQuery {
        SCIMServerQuery(filter: filter)
    }

    /// Search users in `org` with a single-attribute filter, returning the matched usernames.
    private func searchUsernames(
        _ app: Application,
        org: Organization,
        path: String,
        op: SCIMFilterOperator,
        value: String
    ) async throws -> [String] {
        let handler = UserSCIMHandler(db: app.db, organizationID: org.id!)
        let query = userQuery(.attribute(path, op, .string(value)))
        let response = try await handler.search(query: query, context: makeContext())
        return response.Resources.map(\.userName).sorted()
    }

    /// Search groups in `org` with a single-attribute filter, returning the matched display names.
    private func searchGroupNames(
        _ app: Application,
        org: Organization,
        path: String,
        op: SCIMFilterOperator,
        value: String
    ) async throws -> [String] {
        let handler = GroupSCIMHandler(db: app.db, organizationID: org.id!)
        let query = SCIMServerQuery(filter: .attribute(path, op, .string(value)))
        let response = try await handler.search(query: query, context: makeContext())
        return response.Resources.map(\.displayName).sorted()
    }

    @discardableResult
    private func createUser(
        _ builder: TestDataBuilder,
        username: String,
        displayName: String,
        org: Organization
    ) async throws -> User {
        let user = try await builder.createUser(
            username: username,
            email: "\(username.lowercased())@example.com",
            displayName: displayName
        )
        try await builder.addUserToOrganization(user: user, organization: org)
        return user
    }

    @Test("Grouped conjunctions retain resource-specific attributes and organization scope")
    func groupedConjunctions() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Filter Org")
            let other = try await builder.createOrganization(name: "Other Filter Org")
            try await createUser(builder, username: "alice", displayName: "Platform", org: org)
            try await createUser(builder, username: "bob", displayName: "Design", org: org)
            try await createUser(builder, username: "aliceOther", displayName: "Platform", org: other)
            _ = try await builder.createGroup(name: "Platform", description: "", organization: org)
            _ = try await builder.createGroup(name: "Design", description: "", organization: org)
            _ = try await builder.createGroup(name: "Platform Other", description: "", organization: other)

            let userFilter = SCIMFilterExpression.group(
                .logical(
                    .and, .present("userName"),
                    .logical(
                        .and, .attribute("displayName", .contains, .string("PLAT")),
                        .attribute("userName", .notEqual, .string("bob")))))
            let users = try await UserSCIMHandler(db: app.db, organizationID: org.id!).search(
                query: SCIMServerQuery(filter: userFilter), context: makeContext())
            #expect(users.Resources.map(\.userName) == ["alice"])

            let groupFilter = SCIMFilterExpression.group(
                .logical(
                    .and, .present("displayName"), .attribute("displayName", .notEqual, .string("Design"))))
            let groups = try await GroupSCIMHandler(db: app.db, organizationID: org.id!).search(
                query: SCIMServerQuery(filter: groupFilter), context: makeContext())
            #expect(groups.Resources.map(\.displayName) == ["Platform"])
        }
    }

    @Test("Unsupported logical filters are rejected for both resource kinds")
    func unsupportedLogicalFilters() async throws {
        try await withTestApp { app in
            let org = try await TestDataBuilder(db: app.db).createOrganization(name: "Filter Org")
            let attribute = SCIMFilterExpression.attribute("displayName", .equal, .string("Platform"))
            for filter in [
                SCIMFilterExpression.not(attribute), .logical(.or, attribute, attribute),
                .logical(.not, attribute, attribute),
            ] {
                await #expect(throws: SCIMServerError.self) {
                    try await UserSCIMHandler(db: app.db, organizationID: org.id!).search(
                        query: SCIMServerQuery(filter: filter), context: makeContext())
                }
                await #expect(throws: SCIMServerError.self) {
                    try await GroupSCIMHandler(db: app.db, organizationID: org.id!).search(
                        query: SCIMServerQuery(filter: filter), context: makeContext())
                }
            }
        }
    }

    // MARK: - User username filters

    @Test("User co (contains) is case-insensitive")
    func testUserContainsCaseInsensitive() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "Alice", displayName: "Alice Anderson", org: org)
            try await createUser(builder, username: "bob", displayName: "Bob Builder", org: org)
            try await createUser(builder, username: "CAROL", displayName: "Carol Danvers", org: org)

            // Lowercase query must match the mixed-case "Alice".
            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .contains, value: "lic") == ["Alice"])
            // Uppercase query must match the lowercase "bob".
            #expect(try await searchUsernames(app, org: org, path: "userName", op: .contains, value: "OB") == ["bob"])
        }
    }

    @Test("User sw (startsWith) is case-insensitive")
    func testUserStartsWithCaseInsensitive() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "Alice", displayName: "Alice Anderson", org: org)
            try await createUser(builder, username: "bob", displayName: "Bob Builder", org: org)
            try await createUser(builder, username: "CAROL", displayName: "Carol Danvers", org: org)

            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .startsWith, value: "ALI") == ["Alice"])
            // "car" should match "CAROL" but not "Alice"/"bob".
            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .startsWith, value: "car") == ["CAROL"])
        }
    }

    @Test("User ew (endsWith) is case-insensitive")
    func testUserEndsWithCaseInsensitive() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "Alice", displayName: "Alice Anderson", org: org)
            try await createUser(builder, username: "CAROL", displayName: "Carol Danvers", org: org)

            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .endsWith, value: "ROL") == ["CAROL"])
            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .endsWith, value: "ICE") == ["Alice"])
        }
    }

    @Test("User eq (equal) matches exactly")
    func testUserEqualExact() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "Alice", displayName: "Alice Anderson", org: org)
            try await createUser(builder, username: "bob", displayName: "Bob Builder", org: org)

            #expect(try await searchUsernames(app, org: org, path: "userName", op: .equal, value: "Alice") == ["Alice"])
            #expect(try await searchUsernames(app, org: org, path: "userName", op: .equal, value: "nobody").isEmpty)
        }
    }

    // MARK: - User displayName filters

    @Test("User displayName co/sw/ew are case-insensitive")
    func testUserDisplayNameFilters() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "alice", displayName: "Alice Anderson", org: org)
            try await createUser(builder, username: "bob", displayName: "Bob Builder", org: org)

            #expect(
                try await searchUsernames(app, org: org, path: "displayName", op: .contains, value: "BUILD") == ["bob"])
            #expect(
                try await searchUsernames(app, org: org, path: "displayName", op: .startsWith, value: "alice") == [
                    "alice"
                ])
            #expect(
                try await searchUsernames(app, org: org, path: "displayName", op: .endsWith, value: "anderson") == [
                    "alice"
                ])
        }
    }

    // MARK: - Escaping & scoping

    @Test("User co escapes LIKE wildcards so they match literally")
    func testUserContainsEscapesWildcards() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            try await createUser(builder, username: "tenPercent", displayName: "No Symbol", org: org)
            try await createUser(builder, username: "ten_off", displayName: "Has % Percent", org: org)

            // Underscores are valid username characters; percent signs belong
            // in display names. Both must match literally, not as SQL wildcards.
            #expect(
                try await searchUsernames(app, org: org, path: "userName", op: .contains, value: "_") == ["ten_off"])
            #expect(
                try await searchUsernames(app, org: org, path: "displayName", op: .contains, value: "%") == ["ten_off"])
        }
    }

    @Test("User filter is scoped to the organization")
    func testUserFilterRespectsOrganizationScope() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let orgA = try await builder.createOrganization(name: "Org A")
            let orgB = try await builder.createOrganization(name: "Org B")
            try await createUser(builder, username: "Alice", displayName: "Alice Anderson", org: orgA)
            try await createUser(builder, username: "AliceClone", displayName: "Alice Clone", org: orgB)

            // "alice" matches both usernames case-insensitively, but only Org A's user
            // should be returned when searching Org A.
            #expect(
                try await searchUsernames(app, org: orgA, path: "userName", op: .contains, value: "alice") == ["Alice"])
            #expect(
                try await searchUsernames(app, org: orgB, path: "userName", op: .contains, value: "alice") == [
                    "AliceClone"
                ])
        }
    }

    // MARK: - Group displayName filters

    @Test("Group displayName co/sw/ew/eq behave correctly and case-insensitively")
    func testGroupDisplayNameFilters() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            _ = try await builder.createGroup(name: "Platform", description: "", organization: org)
            _ = try await builder.createGroup(name: "platform-eng", description: "", organization: org)
            _ = try await builder.createGroup(name: "Design", description: "", organization: org)

            #expect(
                try await searchGroupNames(app, org: org, path: "displayName", op: .contains, value: "PLAT") == [
                    "Platform", "platform-eng",
                ])
            #expect(
                try await searchGroupNames(app, org: org, path: "displayName", op: .startsWith, value: "plat") == [
                    "Platform", "platform-eng",
                ])
            #expect(
                try await searchGroupNames(app, org: org, path: "displayName", op: .endsWith, value: "ENG") == [
                    "platform-eng"
                ])
            #expect(
                try await searchGroupNames(app, org: org, path: "displayName", op: .equal, value: "Design") == [
                    "Design"
                ])
        }
    }

    @Test("Group filter is scoped to the organization")
    func testGroupFilterRespectsOrganizationScope() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let orgA = try await builder.createOrganization(name: "Org A")
            let orgB = try await builder.createOrganization(name: "Org B")
            _ = try await builder.createGroup(name: "Platform", description: "", organization: orgA)
            _ = try await builder.createGroup(name: "PlatformClone", description: "", organization: orgB)

            #expect(
                try await searchGroupNames(app, org: orgA, path: "displayName", op: .contains, value: "platform") == [
                    "Platform"
                ])
            #expect(
                try await searchGroupNames(app, org: orgB, path: "displayName", op: .contains, value: "platform") == [
                    "PlatformClone"
                ])
        }
    }

    // MARK: - Identifiers

    @Test("Resources are found by their own ID and by the identity provider's")
    func identifierFilters() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            let other = try await builder.createOrganization(name: "Org B")
            let orgID = try org.requireID()
            let alice = try await createUser(builder, username: "alice", displayName: "Alice", org: org)
            let bob = try await createUser(builder, username: "bob", displayName: "Bob", org: org)
            let ops = try await builder.createGroup(name: "Ops", description: "", organization: org)
            _ = try await builder.createGroup(name: "Design", description: "", organization: org)
            let aliceID = try alice.requireID()
            let bobID = try bob.requireID()
            let opsID = try ops.requireID()
            try await ops.addMember(aliceID, on: app.db)
            // The same ID for a user, for a group, and in another directory.
            for (organizationID, type, internalID) in [
                (orgID, SCIMExternalID.ResourceType.user, aliceID),
                (orgID, .group, opsID), (try other.requireID(), .user, bobID),
            ] {
                try await SCIMExternalID.upsert(
                    organizationID: organizationID, resourceType: type, externalId: "ext-1",
                    internalId: internalID, on: app.db)
            }

            func users(_ filter: String) async throws -> [String] {
                try await UserSCIMHandler(db: app.db, organizationID: orgID).search(
                    query: SCIMServerQuery(filter: try SCIMFilterParser.parse(filter)), context: makeContext()
                ).Resources.map(\.userName).sorted()
            }
            func groups(_ filter: String) async throws -> [String] {
                try await GroupSCIMHandler(db: app.db, organizationID: orgID).search(
                    query: SCIMServerQuery(filter: try SCIMFilterParser.parse(filter)), context: makeContext()
                ).Resources.map(\.displayName).sorted()
            }

            #expect(try await users("externalId eq \"ext-1\"") == ["alice"])
            #expect(try await users("externalId eq \"ext-2\"").isEmpty)
            #expect(try await users("externalId ne \"ext-1\"") == ["bob"])
            #expect(try await users("externalId pr") == ["alice"])
            #expect(try await users("id eq \"\(bobID)\"") == ["bob"])
            #expect(try await users("id eq \"nobody\"").isEmpty)
            #expect(try await users("active eq true") == ["alice", "bob"])
            #expect(try await users("active ne true").isEmpty)
            #expect(try await groups("externalId eq \"ext-1\"") == ["Ops"])
            #expect(try await groups("id eq \"\(opsID)\"") == ["Ops"])
            #expect(try await groups("members eq \"\(aliceID)\"") == ["Ops"])
            #expect(try await groups("members eq \"\(bobID)\"").isEmpty)
        }
    }

    /// The answer to a filter that is left out holds everybody, and an identity
    /// provider takes the first of them for the account it asked about.
    @Test("A filter that can't be evaluated is refused rather than left out")
    func unsupportedFiltersAreRefused() async throws {
        try await withTestApp { app in
            let org = try await TestDataBuilder(db: app.db).createOrganization(name: "Org A")
            let filters: [SCIMFilterExpression] = [
                .attribute("nickName", .equal, .string("x")), .present("nickName"),
                .attribute("displayName", .greaterThan, .string("x")),
                .attribute("externalId", .contains, .string("x")), .attribute("id", .startsWith, .string("x")),
                .logical(.and, .present("displayName"), .attribute("meta.version", .equal, .string("x"))),
            ]
            for filter in filters + [.attribute("active", .equal, .string("maybe")), .present("title")] {
                await #expect(throws: SCIMServerError.self, "\(filter)") {
                    try await UserSCIMHandler(db: app.db, organizationID: org.requireID()).search(
                        query: SCIMServerQuery(filter: filter), context: makeContext())
                }
            }
            for filter in filters + [.attribute("members", .notEqual, .string("x"))] {
                await #expect(throws: SCIMServerError.self, "\(filter)") {
                    try await GroupSCIMHandler(db: app.db, organizationID: org.requireID()).search(
                        query: SCIMServerQuery(filter: filter), context: makeContext())
                }
            }
        }
    }

    @Test("Pages follow one order and say how many resources they hold")
    func pagesAreStable() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            let names = (0..<5).map { "user\($0)" }
            for name in names {
                let user = try await createUser(builder, username: name, displayName: name, org: org)
                _ = try await builder.createGroup(name: name, description: "", organization: org)
                // An update moves a row within the table, and so within an unsorted answer.
                if name == "user0" { continue }
                let first = try #require(try await User.query(on: app.db).filter(\.$username == "user0").first())
                first.displayName = "Renamed after \(user.username)"
                try await first.save(on: app.db)
            }
            var users: [String] = []
            var groups: [String] = []
            var sizes: [Int?] = []
            for start in [1, 3, 5] {
                let query = SCIMServerQuery(startIndex: start, count: 2)
                let page = try await UserSCIMHandler(db: app.db, organizationID: org.requireID())
                    .search(query: query, context: makeContext())
                #expect(page.totalResults == 5)
                users += page.Resources.map(\.userName)
                sizes.append(page.itemsPerPage)
                groups += try await GroupSCIMHandler(db: app.db, organizationID: org.requireID())
                    .search(query: query, context: makeContext()).Resources.map(\.displayName)
            }
            #expect(users == names)
            #expect(groups == names)
            #expect(sizes == [2, 2, 1])
        }
    }
}
