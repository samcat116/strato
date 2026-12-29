import AppTestSupport
import Fluent
import Foundation
import SwiftSCIM
import Testing
import Vapor
import VaporTesting

@testable import App

/// Changes by hand to groups that an identity provider fills (#2003).
@Suite("Synced groups", .serialized, .postgresFixture)
struct SyncedGroupTests {
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let admin: User
        let token: String
        let group: App.Group
        /// Members of the organization, by name.
        let people: [String: User]

        var path: String { "/api/organizations/\(organization.id!)/groups/\(group.id!)" }
        func id(_ name: String) -> UUID { people[name]!.id! }

        func send(_ method: HTTPMethod, _ path: String, people names: String...) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if !names.isEmpty { try req.content.encode(AddGroupMemberRequest(userIds: names.map(id))) }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func add(_ name: String) async throws -> TestingHTTPResponse {
            try await send(.POST, "\(path)/members", people: name)
        }

        func remove(_ name: String) async throws -> HTTPStatus {
            let one = try await send(.DELETE, "\(path)/members/\(id(name))").status
            // The same answer for one and for several.
            let several = try await send(.DELETE, "\(path)/members", people: name).status
            #expect(several == one)
            return one
        }

        func shown() async throws -> GroupResponse { try await send(.GET, path).content.decode(GroupResponse.self) }

        /// Who is in the group, and who put them there.
        func members() async throws -> [String: App.UserGroup.Source?] {
            let members = try await send(.GET, "\(path)/members").content.decode([GroupMemberResponse].self)
            return Dictionary(uniqueKeysWithValues: members.map { ($0.username, $0.source) })
        }

        /// Whom nobody can remove by hand.
        func managed() async throws -> Set<String> {
            let members = try await send(.GET, "\(path)/members").content.decode([GroupMemberResponse].self)
            return Set(members.filter(\.managed).map(\.username))
        }

        func join(_ name: String, source: App.UserGroup.Source?) async throws {
            try await App.UserGroup(userID: id(name), groupID: group.requireID(), source: source).save(on: app.db)
        }

        func scimToken(active: Bool = true) async throws -> SCIMToken {
            let token = SCIMToken(
                organizationID: try organization.requireID(), name: "Okta", tokenHash: UUID().uuidString,
                tokenPrefix: "scim_", isActive: active, createdByID: try admin.requireID())
            try await token.save(on: app.db)
            return token
        }

        /// A provider that puts people with the claim "ops" in the group.
        func provider(_ name: String = "Okta") async throws -> OIDCProvider {
            let provider = OIDCProvider(
                organizationID: try organization.requireID(), name: name, clientID: "id", clientSecret: "secret",
                groupsClaim: "groups", groupMappings: [.init(claimValue: "ops", groupID: try group.requireID())])
            try await provider.save(on: app.db)
            return provider
        }
    }

    private func withFixture(synced: Bool = false, _ test: (Fixture) async throws -> Void) async throws {
        // Enough connections for a test that holds a lock while others wait for it.
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Org")
            let admin = try await builder.createUser(username: "admin", email: "admin@example.com")
            try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
            var people: [String: User] = [:]
            for name in ["alice", "bob", "carol"] {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization)
                people[name] = user
            }
            let group = App.Group(
                name: "Ops", description: "", organizationID: try organization.requireID(), scimProvisioned: synced)
            try await group.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, admin: admin,
                    token: try await admin.generateAPIKey(on: app.db), group: group, people: people))
        }
    }

    @Test("Members of a group synced over SCIM can't be changed by hand")
    func scim() async throws {
        try await withFixture(synced: true) { fixture in
            _ = try await fixture.scimToken()
            try await fixture.join("alice", source: .scim)

            let refused = try await fixture.add("bob")
            #expect(refused.status == .conflict && refused.body.string.contains("synced over SCIM"))
            #expect(try await fixture.remove("alice") == .conflict)
            #expect(try await fixture.members() == ["alice": .scim])

            let manager = try #require(try await fixture.shown().managedBy)
            #expect(manager.type == .scim && manager.active)
        }
    }

    @Test("SCIM takes over a group that was made here with its first change, unless machines are in it")
    func adopted() async throws {
        try await withFixture { fixture in
            _ = try await fixture.scimToken()
            let handler = GroupSCIMHandler(
                db: fixture.app.db, organizationID: try fixture.organization.requireID())
            let context = SCIMRequestContext(
                auth: .anonymous, baseURL: URL(string: "http://localhost:8080/scim/v2")!,
                request: SCIMRequest(method: .PATCH, path: "/Groups"))
            let id = try fixture.group.requireID()
            let member = SCIMPatchValue.array([.object(["value": .string(fixture.id("bob").uuidString)])])
            func addBob() async throws {
                _ = try await handler.patch(
                    id: id.uuidString, operations: [SCIMPatchOperation(op: .add, path: "members", value: member)],
                    context: context)
            }

            let project = try await fixture.builder.createProject(
                name: "Home", description: "", organization: fixture.organization)
            let account = ServiceAccount(name: "deployer", projectID: try project.requireID())
            try await account.save(on: fixture.app.db)
            let machine = try #require(
                GroupMachine(IAMPrincipal(type: .serviceAccount, id: account.requireID()), groupID: id))
            try await machine.save(on: fixture.app.db)
            await #expect(throws: SCIMServerError.self) { try await addBob() }
            #expect(try await fixture.members().isEmpty)
            #expect(try await fixture.shown().managedBy == nil)

            try await machine.delete(on: fixture.app.db)
            try await addBob()
            #expect(try await fixture.shown().managedBy?.type == .scim)
            #expect(try await fixture.members() == ["bob": .scim])
            #expect(try await fixture.add("alice").status == .conflict)
            #expect(try await fixture.remove("bob") == .conflict)
        }
    }

    @Test("Updating marks a group that the identity provider is linked to as synced")
    func linkedBeforeUpdate() async throws {
        try await withFixture { fixture in
            _ = try await fixture.scimToken()
            let db = fixture.app.db
            let migration = RecordGroupMemberSource()
            try await migration.revert(on: db)
            let other = App.Group(
                name: "Design", description: "", organizationID: try fixture.organization.requireID())
            try await other.save(on: db)
            let machines = App.Group(
                name: "Robots", description: "", organizationID: try fixture.organization.requireID())
            try await machines.save(on: db)
            let project = try await fixture.builder.createProject(
                name: "Home", description: "", organization: fixture.organization)
            let account = ServiceAccount(name: "deployer", projectID: try project.requireID())
            try await account.save(on: db)
            try await #require(
                GroupMachine(
                    IAMPrincipal(type: .serviceAccount, id: account.requireID()), groupID: machines.requireID())
            ).save(on: db)
            for (id, group) in ["ext-1": fixture.group, "ext-2": machines] {
                try await SCIMExternalID.upsert(
                    organizationID: fixture.organization.requireID(), resourceType: .group, externalId: id,
                    internalId: group.requireID(), on: db)
            }
            try await migration.prepare(on: db)
            // Nobody could take the machines out of a synced group.
            #expect(try await App.Group.find(machines.requireID(), on: db)?.scimProvisioned == false)
            #expect(try await fixture.shown().managedBy?.type == .scim)
            #expect(try await App.Group.find(other.requireID(), on: db)?.scimProvisioned == false)
        }
    }

    @Test("Who was added by hand before the update is listed, and can be removed")
    func leftovers() async throws {
        try await withFixture(synced: true) { fixture in
            _ = try await fixture.scimToken()
            try await fixture.join("alice", source: nil)
            try await fixture.join("bob", source: nil)
            try await fixture.join("carol", source: .manual)

            // The provider names Alice again, so it is known now where she comes from.
            let handler = GroupSCIMHandler(
                db: fixture.app.db, organizationID: try fixture.organization.requireID())
            let context = SCIMRequestContext(
                auth: .anonymous, baseURL: URL(string: "http://localhost:8080/scim/v2")!,
                request: SCIMRequest(method: .PATCH, path: "/Groups"))
            _ = try await handler.patch(
                id: fixture.group.id!.uuidString,
                operations: [
                    SCIMPatchOperation(
                        op: .add, path: "members",
                        value: .array([.object(["value": .string(fixture.id("alice").uuidString)])]))
                ], context: context)
            #expect(try await fixture.members() == ["alice": .scim, "bob": nil, "carol": .manual])

            #expect(try await fixture.remove("alice") == .conflict)
            #expect(try await fixture.remove("bob") == .ok)
            #expect(try await fixture.remove("carol") == .ok)
            #expect(try await fixture.members() == ["alice": .scim])
        }
    }

    @Test("Without a working SCIM token, people here look after the group")
    func syncEnded() async throws {
        try await withFixture(synced: true) { fixture in
            let token = try await fixture.scimToken()
            try await fixture.join("alice", source: .scim)
            #expect(try await fixture.add("bob").status == .conflict)

            token.isActive = false
            try await token.save(on: fixture.app.db)
            #expect(try await fixture.shown().managedBy?.active == false)
            #expect(try await fixture.add("bob").status == .ok)
            #expect(try await fixture.remove("alice") == .ok)
            #expect(try await fixture.members() == ["bob": .manual])
        }
    }

    @Test("A group filled at sign-in only refuses people who sign in with that provider")
    func signIn() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.shown().managedBy == nil)
            let provider = try await fixture.provider()
            let alice = fixture.people["alice"]!
            alice.linkToOIDCProvider(try provider.requireID(), subject: "alice")
            try await alice.save(on: fixture.app.db)

            let refused = try await fixture.add("alice")
            #expect(
                refused.status == .conflict && refused.body.string.contains("'Okta'")
                    && refused.body.string.contains("'alice'"))
            // All or nothing.
            let both = try await fixture.send(.POST, "\(fixture.path)/members", people: "bob", "alice")
            #expect(both.status == .conflict)
            #expect(try await fixture.members().isEmpty)
            #expect(try await fixture.add("bob").status == .ok)

            // Her next sign-in adds her, and only that provider can take her out.
            try await fixture.join("alice", source: nil)
            try await OIDCIdentityService(db: fixture.app.db, logger: fixture.app.logger).syncGroupMemberships(
                user: alice, provider: provider, organizationID: try fixture.organization.requireID(),
                groupValues: ["ops"])
            #expect(try await fixture.members() == ["alice": .signIn, "bob": .manual])
            #expect(try await fixture.remove("alice") == .conflict)
            #expect(try await fixture.remove("bob") == .ok)

            let manager = try #require(try await fixture.shown().managedBy)
            #expect(manager.type == .signIn && manager.provider == "Okta" && manager.active)
            provider.enabled = false
            try await provider.save(on: fixture.app.db)
            #expect(try await fixture.remove("alice") == .ok)
        }
    }

    @Test("Someone who signs in while they are removed by hand is in the group again afterwards")
    func signInDuringRemoval() async throws {
        try await withFixture { fixture in
            let provider = try await fixture.provider()
            let alice = fixture.people["alice"]!
            alice.linkToOIDCProvider(try provider.requireID(), subject: "alice")
            try await alice.save(on: fixture.app.db)
            try await fixture.join("alice", source: nil)
            let app = fixture.app
            let (groupID, aliceID) = (try fixture.group.requireID(), try alice.requireID())
            let organizationID = try fixture.organization.requireID()

            let signingIn = try await app.db.transaction { db in
                #expect(try await Group.lockRow(groupID, on: db))
                let signingIn = Task {
                    try await OIDCIdentityService(db: app.db, logger: app.logger).syncGroupMemberships(
                        user: alice, provider: provider, organizationID: organizationID, groupValues: ["ops"])
                }
                try await waitForLockWaiters(1, on: app.db)
                try await App.UserGroup.query(on: db)
                    .filter(\.$group.$id == groupID).filter(\.$user.$id == aliceID).delete()
                return signingIn
            }
            try await signingIn.value
            #expect(try await fixture.members() == ["alice": .signIn])
        }
    }

    @Test("With two sign-in providers, only the one that is on decides about its people")
    func providerTurnedOff() async throws {
        try await withFixture { fixture in
            let providers = [try await fixture.provider("Okta"), try await fixture.provider("Entra")]
            for (name, provider) in zip(["alice", "bob"], providers) {
                let person = fixture.people[name]!
                person.linkToOIDCProvider(try provider.requireID(), subject: name)
                try await person.save(on: fixture.app.db)
                try await fixture.join(name, source: .signIn)
            }
            #expect(try await fixture.managed() == ["alice", "bob"])

            providers[0].enabled = false
            try await providers[0].save(on: fixture.app.db)
            #expect(try await fixture.managed() == ["bob"])
            #expect(try await fixture.remove("alice") == .ok)
            #expect(try await fixture.add("alice").status == .ok)
            #expect(try await fixture.remove("bob") == .conflict)
            let refused = try await fixture.add("bob")
            #expect(refused.status == .conflict && refused.body.string.contains("'Entra'"))
        }
    }

    @Test("Whom both SCIM and sign-in put in a group stays until neither decides", arguments: [true, false])
    func bothNamed(_ scimFirst: Bool) async throws {
        try await withFixture(synced: true) { fixture in
            let token = try await fixture.scimToken()
            let provider = try await fixture.provider()
            let alice = fixture.people["alice"]!
            alice.linkToOIDCProvider(try provider.requireID(), subject: "alice")
            try await alice.save(on: fixture.app.db)
            for source: App.UserGroup.Source in scimFirst ? [.scim, .signIn, .scim] : [.signIn, .scim, .signIn] {
                try await fixture.group.addMember(alice.requireID(), source: source, on: fixture.app.db)
            }
            provider.enabled = false
            try await provider.save(on: fixture.app.db)
            #expect(try await fixture.managed() == ["alice"])
            #expect(try await fixture.remove("alice") == .conflict)

            provider.enabled = true
            try await provider.save(on: fixture.app.db)
            token.isActive = false
            try await token.save(on: fixture.app.db)
            #expect(try await fixture.remove("alice") == .conflict)

            provider.enabled = false
            try await provider.save(on: fixture.app.db)
            #expect(try await fixture.managed().isEmpty)
            #expect(try await fixture.remove("alice") == .ok)
        }
    }

    @Test("When the sync of a group ends, sign-in goes on deciding about its own people")
    func syncEndedButSignIn() async throws {
        try await withFixture(synced: true) { fixture in
            let token = try await fixture.scimToken()
            let provider = try await fixture.provider()
            let alice = fixture.people["alice"]!
            alice.linkToOIDCProvider(try provider.requireID(), subject: "alice")
            try await alice.save(on: fixture.app.db)
            try await fixture.join("alice", source: .signIn)
            try await fixture.join("bob", source: .scim)
            #expect(try await fixture.shown().managedBy?.type == .scim)
            #expect(try await fixture.managed() == ["alice", "bob"])

            token.isActive = false
            try await token.save(on: fixture.app.db)
            let manager = try #require(try await fixture.shown().managedBy)
            #expect(manager.type == .signIn && manager.active)
            #expect(try await fixture.managed() == ["alice"])
            #expect(try await fixture.remove("alice") == .conflict)
            #expect(try await fixture.remove("bob") == .ok)
            #expect(try await fixture.add("carol").status == .ok)

            // With neither, it is as before: a synced group whose sync has ended.
            provider.enabled = false
            try await provider.save(on: fixture.app.db)
            let last = try #require(try await fixture.shown().managedBy)
            #expect(last.type == .scim && !last.active)
            #expect(try await fixture.remove("alice") == .ok)
        }
    }

    @Test("Any other group can be changed by hand, and says who was")
    func byHand() async throws {
        try await withFixture { fixture in
            let added = try await fixture.add("alice")
            #expect(added.status == .ok)
            // Being named again changes nothing.
            #expect(try await fixture.add("alice").status == .ok)
            #expect(try await fixture.members() == ["alice": .manual])
            #expect(try await fixture.remove("alice") == .ok)
            #expect(try await fixture.members().isEmpty)
        }
    }
}
