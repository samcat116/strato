import AppTestSupport
import Fluent
import Foundation
import SwiftSCIM
import Testing
import Vapor

@testable import App

/// What an identity provider's changes leave behind, above all when they fail.
@Suite("SCIM group and account changes", .serialized, .postgresFixture)
final class SCIMGroupChangeTests: BaseTestCase {
    private struct Fixture {
        let app: Application
        let handler: GroupSCIMHandler
        let organizationID: UUID
        let groupID: UUID
        let alice: UUID
        let bob: UUID
        /// Belongs to another organization.
        let stranger: UUID
        let context = SCIMRequestContext(
            auth: .anonymous, baseURL: URL(string: "http://localhost:8080/scim/v2")!,
            request: SCIMRequest(method: .PATCH, path: "/Groups"))

        var members: Set<UUID> {
            get async throws {
                Set(
                    try await App.UserGroup.query(on: app.db).filter(\.$group.$id == groupID).all().map(\.$user.id))
            }
        }

        func patch(_ operations: SCIMPatchOperation...) async throws -> SCIMGroup {
            try await handler.patch(id: groupID.uuidString, operations: operations, context: context)
        }
    }

    /// A group "Ops" that Alice is in and Bob isn't, next to a group "Design".
    private func withGroup(_ test: @escaping (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Org A")
            let other = try await builder.createOrganization(name: "Org B")
            var ids: [UUID] = []
            for (name, organization) in [("alice", org), ("bob", org), ("stranger", other)] {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization)
                ids.append(try user.requireID())
            }
            let group = try await builder.createGroup(name: "Ops", description: "", organization: org)
            _ = try await builder.createGroup(name: "Design", description: "", organization: org)
            try await group.addMember(ids[0], on: app.db)
            try await test(
                Fixture(
                    app: app, handler: GroupSCIMHandler(db: app.db, organizationID: org.requireID()),
                    organizationID: org.requireID(), groupID: group.requireID(),
                    alice: ids[0], bob: ids[1], stranger: ids[2]))
        }
    }

    private func members(_ ids: UUID...) -> SCIMPatchValue {
        .array(ids.map { .object(["value": .string($0.uuidString)]) })
    }

    @Test("Replacing a group keeps who stays, and leaves strangers out")
    func replaceKeepsWhoStays() async throws {
        try await withGroup { fixture in
            let membership = App.UserGroup.query(on: fixture.app.db).filter(\.$user.$id == fixture.alice)
            let before = try #require(try await membership.first()?.id)

            let group = try await fixture.handler.replace(
                id: fixture.groupID.uuidString,
                with: SCIMGroup(
                    displayName: "Operations",
                    members: [fixture.alice, fixture.bob, fixture.bob, fixture.stranger].map {
                        GroupMember(value: $0.uuidString)
                    }),
                context: fixture.context)

            #expect(group.displayName == "Operations")
            #expect(try await fixture.members == [fixture.alice, fixture.bob])
            #expect(try await membership.first()?.id == before)

            _ = try await fixture.handler.replace(
                id: fixture.groupID.uuidString, with: SCIMGroup(displayName: "Operations"), context: fixture.context)
            #expect(try await fixture.members.isEmpty)
        }
    }

    /// Losing its members takes away what the group allowed them to do.
    @Test("A change that fails leaves the group as it was")
    func failedChangeLeavesGroupAlone() async throws {
        try await withGroup { fixture in
            await #expect(throws: SCIMServerError.self) {
                try await fixture.patch(
                    SCIMPatchOperation(op: .replace, path: "members", value: self.members(fixture.bob)),
                    SCIMPatchOperation(op: .replace, path: "displayName", value: .string("Design")))
            }
            #expect(try await fixture.members == [fixture.alice])

            do {
                _ = try await fixture.patch(
                    SCIMPatchOperation(op: .replace, value: .object(["displayName": .string("Design")])))
                Issue.record("A name that is taken was accepted")
            } catch let error as SCIMServerError {
                #expect(error.statusCode == 409)
            }
            #expect(try await App.Group.find(fixture.groupID, on: fixture.app.db)?.name == "Ops")
        }
    }

    @Test("An operation without a path changes members, name and external ID")
    func operationWithoutPath() async throws {
        try await withGroup { fixture in
            let group = try await fixture.patch(
                SCIMPatchOperation(
                    op: .add,
                    value: .object([
                        // Alice is in the group already.
                        "members": self.members(fixture.alice, fixture.bob, fixture.stranger),
                        "displayName": .string("Operations"), "externalId": .string("ext-1"),
                    ])))
            #expect(group.displayName == "Operations")
            #expect(group.externalId == "ext-1")
            #expect(try await fixture.members == [fixture.alice, fixture.bob])
        }
    }

    @Test("Members are removed one by one or all at once")
    func removeMembers() async throws {
        try await withGroup { fixture in
            _ = try await fixture.patch(
                SCIMPatchOperation(op: .add, path: "members", value: self.members(fixture.bob)),
                SCIMPatchOperation(op: .remove, path: "members[value eq \"\(fixture.alice.uuidString)\"]"))
            #expect(try await fixture.members == [fixture.bob])
            // An empty list names nobody, unlike no list at all.
            _ = try await fixture.patch(SCIMPatchOperation(op: .remove, path: "members", value: .array([])))
            #expect(try await fixture.members == [fixture.bob])
            _ = try await fixture.patch(SCIMPatchOperation(op: .remove, path: "members"))
            #expect(try await fixture.members.isEmpty)
        }
    }

    /// OIDC sign-in finds an account by this ID, so the old one must not go on working.
    @Test("A new external ID takes the place of the old one")
    func externalIDIsReplaced() async throws {
        try await withGroup { fixture in
            for externalID in ["ext-1", "ext-2"] {
                try await SCIMExternalID.upsert(
                    organizationID: fixture.organizationID, resourceType: .user, externalId: externalID,
                    internalId: fixture.alice, on: fixture.app.db)
            }
            func find(_ externalID: String) async throws -> UUID? {
                try await SCIMExternalID.findInternalID(
                    externalId: externalID, resourceType: .user, organizationID: fixture.organizationID,
                    on: fixture.app.db)
            }
            #expect(try await find("ext-1") == nil)
            #expect(try await find("ext-2") == fixture.alice)
        }
    }

    /// Its username would stay taken while the directory can't see the account.
    @Test("An account that can't join its organization isn't created")
    func accountNeedsItsMembership() async throws {
        try await withGroup { fixture in
            await #expect(throws: (any Error).self) {
                try await UserSCIMHandler(db: fixture.app.db, organizationID: UUID()).create(
                    SCIMUser(userName: "carol"), context: fixture.context)
            }
            let carol = try await User.query(on: fixture.app.db).filter(\.$username == "carol").first()
            #expect(carol == nil)
        }
    }
}
