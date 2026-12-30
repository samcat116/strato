import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// Membership is a row of its own, so it can exist without any access. What a
/// member may do comes from policies only.
@Suite("Organization Member Role Tests", .serialized, .postgresFixture)
final class OrganizationMemberRoleTests {
    private struct AddRequest: Content {
        let userEmail: String
        let access: String?
    }

    private func withApp(
        _ test: (Application, Organization, User, String, User) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Role Org")
            let admin = try await builder.createUser(
                username: "roleadmin", email: "roleadmin@example.com", displayName: "Role Admin")
            try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")
            let token = try await admin.generateAPIKey(on: app.db)
            let target = try await builder.createUser(
                username: "roletarget", email: "roletarget@example.com", displayName: "Role Target")
            try await test(app, org, admin, token, target)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func membership(_ userID: UUID, _ orgID: UUID, on db: Database) async throws
        -> UserOrganization?
    {
        try await UserOrganization.query(on: db)
            .filter(\.$user.$id == userID)
            .filter(\.$organization.$id == orgID)
            .first()
    }

    private func orgBindings(_ userID: UUID, _ orgID: UUID, on db: Database) async throws -> [UUID] {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$principalID == userID)
            .filter(\.$nodeType == IAMNodeType.organization.rawValue)
            .filter(\.$nodeID == orgID)
            .all()
            .map(\.roleID)
    }

    private func acceptInvitation(in org: Organization, as target: User, on app: Application) async throws {
        let userID = try target.requireID()
        let orgID = try org.requireID()
        #expect(try await membership(userID, orgID, on: app.db) == nil)
        #expect(try await orgBindings(userID, orgID, on: app.db).isEmpty)

        let token = try await target.generateAPIKey(on: app.db)
        try await app.test(.GET, "/api/organizations/invitations") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { res in
            #expect(res.status == .ok)
            let inbox = try res.content.decode([OrganizationInvitationResponse].self)
            #expect(inbox.map(\.organizationID) == [orgID])
            #expect(inbox.first?.userEmail == target.email)
        }

        let invite = try #require(try await OrganizationInvitation.query(on: app.db).first())
        let path = "/api/organizations/\(orgID)/invitations/\(try invite.requireID())/accept"
        for status in [HTTPStatus.noContent, .notFound] {
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == status)
            }
        }
        #expect(try await User.find(userID, on: app.db)?.currentOrganizationId == orgID)
        #expect(try await membership(userID, orgID, on: app.db) != nil)
    }

    @Test("An invitation can only be accepted by its target and can be declined or withdrawn")
    func invitationConsent() async throws {
        try await withApp { app, org, _, token, target in
            let orgID = try org.requireID()
            let targetToken = try await target.generateAPIKey(on: app.db)
            let path = "/api/organizations/\(orgID)"
            for cancelToken in [targetToken, token] {
                for status in [HTTPStatus.created, .conflict] {
                    try await app.test(.POST, "\(path)/members") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        try req.content.encode(AddRequest(userEmail: target.email, access: "admin"))
                    } afterResponse: { res in
                        #expect(res.status == status)
                    }
                }
                let invite = try #require(try await OrganizationInvitation.query(on: app.db).first())
                try await app.test(.GET, "\(path)/invitations") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    let sent = try res.content.decode([OrganizationInvitationResponse].self)
                    #expect(sent.first?.id == invite.id)
                    #expect(sent.first?.roleDisplayName == "admin")
                }
                let invitationPath = "\(path)/invitations/\(try invite.requireID())"
                try await app.test(.POST, "\(invitationPath)/accept") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .notFound)
                }
                try await app.test(.DELETE, invitationPath) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: cancelToken)
                } afterResponse: { res in
                    #expect(res.status == .noContent)
                }
                try await app.test(.POST, "\(invitationPath)/accept") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: targetToken)
                } afterResponse: { res in
                    #expect(res.status == .notFound)
                }
                #expect(try await membership(target.id!, orgID, on: app.db) == nil)
                #expect(try await orgBindings(target.id!, orgID, on: app.db).isEmpty)
            }
        }
    }

    @Test("An inviter sees whose account an address leads to, and can insist on it")
    func inviteeIsNamed() async throws {
        try await withApp { app, org, _, token, target in
            let path = "/api/organizations/\(try org.requireID())"
            let targetToken = try await target.generateAPIKey(on: app.db)
            func lookUp(_ email: String, as caller: String) async throws -> TestingHTTPResponse {
                try await app.sendRequest(.GET, "\(path)/invitations/account?email=\(email)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: caller)
                }
            }
            let account = try await lookUp(target.email, as: token)
            #expect(account.status == .ok)
            #expect(try account.content.decode(InvitableAccountResponse.self).username == target.username)
            #expect(try await lookUp("nobody@example.com", as: token).status == .notFound)
            // Looking up who uses an address is for people who may invite.
            #expect(try await lookUp(target.email, as: targetToken).status == .forbidden)

            for (username, status) in [("someone-else", HTTPStatus.conflict), (target.username, .created)] {
                try await app.test(.POST, "\(path)/members") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["userEmail": target.email, "username": username])
                } afterResponse: { res in
                    #expect(res.status == status)
                }
            }
            try await app.test(.GET, "\(path)/invitations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                let sent = try res.content.decode([OrganizationInvitationResponse].self)
                #expect(sent.map(\.username) == [target.username])
            }
        }
    }

    @Test("Recycling both email and username does not redirect a confirmed invitation")
    func inviteeIdentityCannotBeRecycled() async throws {
        try await withApp { app, org, _, token, target in
            let path = "/api/organizations/\(try org.requireID())"
            let email = target.email
            let username = target.username
            let response = try await app.sendRequest(.GET, "\(path)/invitations/account?email=\(email)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            }
            #expect(response.status == .ok)
            let account = try response.content.decode(InvitableAccountResponse.self)
            #expect(account.accountID == target.id)

            // Both fields are mutable and their unique values may be reused.
            target.username = "renamed-target"
            target.email = "renamed@example.com"
            try await target.save(on: app.db)
            let replacement = try await TestDataBuilder(db: app.db).createUser(username: username, email: email)
            #expect(replacement.id != account.accountID)

            try await app.test(.POST, "\(path)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "userEmail": email, "username": username, "accountID": account.accountID.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            #expect(try await OrganizationInvitation.query(on: app.db).count() == 0)
        }
    }

    @Test("Concurrent declines and withdrawals serialize without a second pool connection")
    func concurrentCancellation() async throws {
        try await withApp { app, org, admin, token, target in
            let orgID = try org.requireID()
            let invite = OrganizationInvitation(
                userID: target.id!, organizationID: orgID, invitedBy: admin.id!, roleID: nil)
            try await invite.save(on: app.db)
            let path = "/api/organizations/\(orgID)/invitations/\(try invite.requireID())"
            let outsider = try await TestDataBuilder(db: app.db).createUser()
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)
            try await app.test(.DELETE, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            let targetToken = try await target.generateAPIKey(on: app.db)
            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for caller in [token, targetToken, token, targetToken] {
                    group.addTask {
                        try await app.sendRequest(.DELETE, path) { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: caller)
                        }.status
                    }
                }
                return try await group.reduce(into: [HTTPStatus]()) { $0.append($1) }
            }
            #expect(statuses.filter { $0 == .noContent }.count == 1)
            #expect(statuses.filter { $0 == .notFound }.count == 3)
            #expect(try await OrganizationInvitation.find(invite.id, on: app.db) == nil)
        }
    }

    @Test("Periodic maintenance removes expired invitations and preserves pending ones")
    func invitationRetention() async throws {
        try await withApp { app, org, admin, _, target in
            let other = try await TestDataBuilder(db: app.db).createOrganization(name: "Other")
            let expired = OrganizationInvitation(
                userID: target.id!, organizationID: org.id!, invitedBy: admin.id!, roleID: nil)
            expired.expiresAt = Date().addingTimeInterval(-60)
            try await expired.save(on: app.db)
            let pending = OrganizationInvitation(
                userID: target.id!, organizationID: other.id!, invitedBy: admin.id!, roleID: nil)
            try await pending.save(on: app.db)

            try await app.agentMaintenance.runTick(number: 120)
            #expect(try await OrganizationInvitation.find(expired.id, on: app.db) == nil)
            #expect(try await OrganizationInvitation.find(pending.id, on: app.db) != nil)
        }
    }

    @Test("Expired invitations and invitations from former admins cannot create membership")
    func staleInvitation() async throws {
        try await withApp { app, org, admin, _, target in
            let orgID = try org.requireID()
            let token = try await target.generateAPIKey(on: app.db)
            let invite = OrganizationInvitation(
                userID: target.id!, organizationID: orgID, invitedBy: admin.id!, roleID: IAMRole.admin.seededID)
            invite.expiresAt = Date().addingTimeInterval(-60)
            try await invite.save(on: app.db)
            let path = "/api/organizations/\(orgID)/invitations/\(try invite.requireID())/accept"
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
            invite.expiresAt = Date().addingTimeInterval(600)
            try await invite.save(on: app.db)
            try await RoleBinding.query(on: app.db).filter(\.$principalID == admin.requireID()).delete()
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await membership(target.id!, orgID, on: app.db) == nil)
            #expect(try await orgBindings(target.id!, orgID, on: app.db).isEmpty)
        }
    }

    @Test("An invitation without access makes a bare member")
    func bareMembership() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, access: nil))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == nil)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db).isEmpty)
        }
    }

    @Test("The invitee gets the access that the invitation names")
    func invitedAsAdmin() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, access: "admin"))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(
                try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == IAMRole.admin.seededID)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [IAMRole.admin.seededID])
        }
    }

    @Test("The last admin can't be removed")
    func lastAdminGuard() async throws {
        try await withApp { app, org, admin, token, _ in
            try await app.test(.DELETE, "/api/organizations/\(org.id!)/members/\(admin.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("last admin"))
            }
        }
    }

    @Test("Removing two admins at once leaves one")
    func concurrentAdminRemovals() async throws {
        try await withApp { app, org, admin, _, target in
            let builder = TestDataBuilder(db: app.db)
            try await builder.addUserToOrganization(user: target, organization: org, role: "admin")
            // Someone who may still do it once either of them is gone.
            let token = try await builder.createUser(
                username: "root", email: "root@example.com", isSystemAdmin: true
            ).generateAPIKey(on: app.db)

            let organizationID = try org.requireID()
            let userIDs = [try admin.requireID(), try target.requireID()]
            let statuses = await withTaskGroup(of: HTTPStatus?.self) { group in
                for userID in userIDs {
                    group.addTask {
                        var status: HTTPStatus?
                        _ = try? await app.test(
                            .DELETE, "/api/organizations/\(organizationID)/members/\(userID)"
                        ) { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        } afterResponse: { res in
                            status = res.status
                        }
                        return status
                    }
                }
                return await group.reduce(into: [HTTPStatus]()) { result, status in
                    if let status { result.append(status) }
                }
            }

            #expect(statuses.filter { $0 == .noContent }.count == 1)
            #expect(statuses.filter { $0 == .badRequest }.count == 1)

            let adminBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue)
                .filter(\.$roleID == IAMRole.admin.seededID)
                .filter(\.$nodeType == IAMNodeType.organization.rawValue)
                .filter(\.$nodeID == organizationID)
                .active()
                .count()
            #expect(adminBindings == 1)
        }
    }

    @Test("Accepting an invitation makes a policy")
    func invitationWithAccess() async throws {
        try await withApp { app, org, admin, token, target in
            let invited = try await app.send(
                .POST, "/api/organizations/\(org.requireID())/members",
                json: ["userEmail": target.email, "access": "operator"], token: token)
            #expect(invited.status == .created, "\(invited.body.string)")
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [IAMRole.operator.seededID])
            #expect(try await AccessPolicy.query(on: app.db).filter(\.$origin == .invitation).count() == 1)
        }
    }
}
