import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Pins the issue #482 audit decision for org member management:
/// `addMember` / `removeMember` / `updateMemberRole` / `getMembers` authorize
/// through the Cedar evaluator (`org:update` / `org:read`, and `iam:setPolicy`
/// where a role is granted, changed or removed), not through inline
/// `UserOrganization.role` reads, and system admins bypass like everywhere
/// else in the API.
@Suite("Organization Member Authorization Tests", .serialized, .postgresFixture)
final class OrganizationMemberAuthzTests {
    private struct AddRequest: Content {
        let userEmail: String
        let role: UUID?
    }

    private struct UpdateRequest: Content {
        let role: UUID?
    }

    private func withMemberAuthzApp(
        _ test: (Application, Organization, User, String, User) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Authz Org")

            let caller = try await builder.createUser(
                username: "authzcaller",
                email: "authzcaller@example.com",
                displayName: "Authz Caller",
                isSystemAdmin: false
            )
            try await builder.addUserToOrganization(user: caller, organization: org, role: "member")
            let callerToken = try await caller.generateAPIKey(on: app.db)

            let target = try await builder.createUser(
                username: "authztarget",
                email: "authztarget@example.com",
                displayName: "Authz Target",
                isSystemAdmin: false
            )

            try await test(app, org, caller, callerToken, target)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    @Test("Member management 403s for a caller without org admin")
    func memberManagementRequiresOrgAdmin() async throws {
        try await withMemberAuthzApp { app, org, _, callerToken, target in
            // The caller is a bare "member" with no admin binding, so the
            // evaluator denies member management.
            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: callerToken)
                try req.content.encode(AddRequest(userEmail: target.email, role: nil))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            try await app.test(.DELETE, "/api/organizations/\(org.id!)/members/\(target.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: callerToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            try await app.test(.PATCH, "/api/organizations/\(org.id!)/members/\(target.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: callerToken)
                try req.content.encode(UpdateRequest(role: IAMRole.admin.seededID))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("Member list 403s for a caller outside the organization")
    func memberListRequiresMembership() async throws {
        try await withMemberAuthzApp { app, org, _, _, _ in
            // Not a member of the org: no membership-derived org:read, no
            // binding — the evaluator denies the member list.
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "authz-outsider", email: "authz-outsider@example.com")
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)

            try await app.test(.GET, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("System admins manage members without any org membership or binding")
    func systemAdminBypassesMemberManagement() async throws {
        // Pins the platform-bypass semantics these routes get from `req.can` —
        // the tier-1 `platform-system-admin` policy.
        try await withMemberAuthzApp { app, org, _, _, target in
            let builder = TestDataBuilder(db: app.db)
            let sysAdmin = try await builder.createUser(
                username: "authzsysadmin",
                email: "authzsysadmin@example.com",
                displayName: "Authz Sysadmin",
                isSystemAdmin: true
            )
            let sysAdminToken = try await sysAdmin.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/organizations/\(org.id!)/members") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: sysAdminToken)
                try req.content.encode(AddRequest(userEmail: target.email, role: nil))
            } afterResponse: { res in
                #expect(res.status == .created)
            }
        }
    }

    @Test("Someone who may only update the organization can't hand out or take away roles")
    func organizationUpdateGrantsNoRoles() async throws {
        try await withMemberAuthzApp { app, org, caller, callerToken, target in
            let organizationID = try org.requireID()
            let node = IAMNode(type: .organization, id: organizationID)
            let builder = TestDataBuilder(db: app.db)
            let member = try await builder.createUser(username: "authzmember", email: "authzmember@example.com")
            try await builder.addUserToOrganization(user: member, organization: org, role: "viewer")
            let roleID = UUID()
            let actions = ["org:read", "org:update"]
            try await IAMRoleDefinition(
                id: roleID, name: "Front office", ownerType: .organization, ownerID: organizationID,
                cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: actions),
                actions: actions, managed: false
            ).save(on: app.db)
            _ = try await RoleBindingService.grant(
                principalType: .user, principalID: caller.requireID(), roleID: roleID,
                nodeType: .organization, nodeID: organizationID, createdBy: nil, on: app.db)
            let version = try await PolicySetVersionService.withPolicySetChange(on: app.db) { db in
                try await PolicySetVersionService.bump(reason: "test role", on: db)
                return try await PolicySetVersionService.current(on: db)
            }
            await app.cedarPolicySet.rebuild(version: version, on: app.db)

            func send(_ method: HTTPMethod, _ path: String, _ body: (some Content)? = String?.none) async throws
                -> HTTPStatus
            {
                var status = HTTPStatus.internalServerError
                try await app.test(method, "/api/organizations/\(organizationID)/members\(path)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: callerToken)
                    if let body { try req.content.encode(body) }
                } afterResponse: {
                    status = $0.status
                }
                return status
            }

            let admin = IAMRole.admin.seededID
            #expect(
                try await send(.PATCH, "/\(caller.requireID())", UpdateRequest(role: admin)) == .forbidden)
            #expect(try await send(.PATCH, "/\(member.requireID())", UpdateRequest(role: nil)) == .forbidden)
            #expect(try await send(.DELETE, "/\(member.requireID())") == .forbidden)
            #expect(
                try await send(.POST, "", AddRequest(userEmail: target.email, role: admin)) == .forbidden)
            #expect(
                try await RoleBinding.query(on: app.db)
                    .filter(\.$principalID == member.requireID()).filter(\.$nodeID == node.id).count() == 1)

            // Inviting someone who gets no role is still theirs to do.
            #expect(try await send(.POST, "", AddRequest(userEmail: target.email, role: nil)) == .created)
        }
    }
}
