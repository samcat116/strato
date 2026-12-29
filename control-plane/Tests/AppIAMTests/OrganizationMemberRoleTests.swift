import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// Organization membership remains relational so it can exist without a
/// grant. Any role attached to that membership is a canonical UUID and its
/// binding is the sole authorization representation.
@Suite("Organization Member Role Tests", .serialized, .postgresFixture)
final class OrganizationMemberRoleTests {
    private struct AddRequest: Content {
        let userEmail: String
        let role: UUID?
    }

    private struct UpdateRequest: Content {
        let role: UUID?
    }

    private struct InvalidRoleRequest: Content {
        let userEmail: String
        let role: String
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

    private func makeRole(
        name: String, organizationID: UUID, actions: [String] = ["vm:read"], on db: Database
    ) async throws -> IAMRoleDefinition {
        let id = UUID()
        let role = IAMRoleDefinition(
            id: id, name: name, ownerType: .organization, ownerID: organizationID,
            cedarText: RoleDescriptor.canonicalPermitText(id: id, actions: actions),
            actions: actions, managed: false)
        try await role.save(on: db)
        return role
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
                        try req.content.encode(AddRequest(userEmail: target.email, role: IAMRole.admin.seededID))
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
            try await RoleBindingService.setExclusiveGrant(
                principalType: .user, principalID: admin.id!, roleID: nil,
                node: IAMNode(type: .organization, id: orgID), createdBy: nil, on: app.db)
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await membership(target.id!, orgID, on: app.db) == nil)
            #expect(try await orgBindings(target.id!, orgID, on: app.db).isEmpty)
        }
    }

    @Test("Bare membership stores no role UUID and creates no binding")
    func bareMembership() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, role: nil))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == nil)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db).isEmpty)
        }
    }

    @Test("A role name is rejected at the UUID-only request boundary")
    func roleNameRejected() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(InvalidRoleRequest(userEmail: target.email, role: "admin"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            #expect(try await membership(target.id!, org.id!, on: app.db) == nil)
        }
    }

    @Test("The seeded admin UUID is stored and bound without normalization")
    func seededAdminUUID() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, role: IAMRole.admin.seededID))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(
                try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == IAMRole.admin.seededID)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [IAMRole.admin.seededID])
        }
    }

    @Test("An org-owned role UUID is stored and bound")
    func customRoleUUID() async throws {
        try await withApp { app, org, _, token, target in
            let role = try await makeRole(name: "auditor", organizationID: org.id!, on: app.db)
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, role: role.id!))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == role.id!)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [role.id!])
        }
    }

    @Test("A role owned by another organization is rejected")
    func foreignRoleUUID() async throws {
        try await withApp { app, org, _, token, target in
            let otherOrg = try await TestDataBuilder(db: app.db).createOrganization(name: "Foreign Org")
            let role = try await makeRole(name: "foreign", organizationID: otherOrg.id!, on: app.db)
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, role: role.id!))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            #expect(try await membership(target.id!, org.id!, on: app.db) == nil)
        }
    }

    @Test("Member list returns canonical ids and display names")
    func memberListDisplayName() async throws {
        try await withApp { app, org, _, token, target in
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(AddRequest(userEmail: target.email, role: IAMRole.editor.seededID))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
            try await acceptInvitation(in: org, as: target, on: app)
            try await app.test(.GET, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode([OrganizationMemberResponse].self)
                let member = try #require(body.first { $0.id == target.id })
                #expect(member.role == IAMRole.editor.seededID)
                #expect(member.roleDisplayName == "editor")
            }
        }
    }

    @Test("The last seeded-admin binding cannot be replaced")
    func lastAdminGuard() async throws {
        try await withApp { app, org, admin, token, _ in
            try await app.test(.PATCH, "/api/organizations/\(org.id!)/members/\(admin.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateRequest(role: IAMRole.editor.seededID))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("last admin"))
            }
        }
    }

    @Test("Updating a member replaces the authoritative binding and role metadata")
    func updateRole() async throws {
        try await withApp { app, org, _, token, target in
            let builder = TestDataBuilder(db: app.db)
            try await builder.addUserToOrganization(user: target, organization: org, role: "admin")

            try await app.test(.PATCH, "/api/organizations/\(org.id!)/members/\(target.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateRequest(role: IAMRole.editor.seededID))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            #expect(
                try await membership(target.id!, org.id!, on: app.db)?.shownRole(on: app.db) == IAMRole.editor.seededID)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [IAMRole.editor.seededID])
        }
    }

    @Test("Concurrent admin demotions leave one administrator")
    func concurrentAdminDemotions() async throws {
        try await withApp { app, org, admin, token, target in
            try await TestDataBuilder(db: app.db).addUserToOrganization(
                user: target, organization: org, role: "admin")

            let organizationID = try org.requireID()
            let userIDs = [try admin.requireID(), try target.requireID()]
            let statuses = await withTaskGroup(of: HTTPStatus?.self) { group in
                for userID in userIDs {
                    group.addTask {
                        var status: HTTPStatus?
                        _ = try? await app.test(
                            .PATCH, "/api/organizations/\(organizationID)/members/\(userID)"
                        ) { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: token)
                            try req.content.encode(UpdateRequest(role: nil))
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

            #expect(statuses.filter { $0 == .ok }.count == 1)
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

    @Test("An invitation says what the invitee may do, and only the older ways are marked as deprecated")
    func invitationWithAccess() async throws {
        try await withApp { app, org, admin, token, target in
            let members = "/api/organizations/\(org.id!)/members"
            func send(
                _ method: HTTPMethod, _ path: String, _ body: [String: String]? = nil
            ) async throws -> TestingHTTPResponse {
                let headers = HTTPHeaders([("Authorization", "Bearer \(token)")])
                var answer: TestingHTTPResponse?
                try await app.test(method, path, headers: headers) { req in
                    if let body { try req.content.encode(body) }
                } afterResponse: { res in
                    answer = res
                }
                return try #require(answer)
            }
            let both = try await send(
                .POST, members,
                ["userEmail": target.email, "access": "editor", "role": IAMRole.viewer.seededID.uuidString])
            #expect(both.status == .badRequest)

            let invited = try await send(.POST, members, ["userEmail": target.email, "access": "operator"])
            #expect(invited.status == .created, "\(invited.body.string)")
            #expect(!invited.headers.contains(name: "Deprecation"))
            try await acceptInvitation(in: org, as: target, on: app)
            #expect(try await orgBindings(target.id!, org.id!, on: app.db) == [IAMRole.operator.seededID])
            #expect(try await AccessPolicy.query(on: app.db).filter(\.$origin == .invitation).count() == 1)

            let other = try await TestDataBuilder(db: app.db).createUser(
                username: "older", email: "older@example.com", displayName: "Older")
            let older = try await send(
                .POST, members, ["userEmail": other.email, "role": IAMRole.viewer.seededID.uuidString])
            #expect(older.status == .created)
            #expect(older.headers.first(name: "Deprecation") == "@1798502400")

            // The endpoint for a role says where to go, the list of members stays.
            let changed = try await send(
                .PATCH, "\(members)/\(target.id!)", ["role": IAMRole.editor.seededID.uuidString])
            #expect(changed.status == .ok)
            #expect(changed.headers.first(name: "Deprecation") == "@1798502400")
            #expect(changed.headers.first(name: .link) == "</api/policies>; rel=\"successor-version\"")
            #expect(try await !send(.GET, members).headers.contains(name: "Deprecation"))
        }
    }
}
