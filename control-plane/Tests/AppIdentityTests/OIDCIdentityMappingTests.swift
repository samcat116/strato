import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for OIDC authorization & identity mapping (issue #363): group/role
/// claim extraction, JIT provisioning with a configurable default role, IdP
/// group membership sync, org role reconciliation, and SCIM ↔ OIDC
/// convergence. Drives `OIDCIdentityService` directly (no fake IdP needed —
/// the service starts after ID-token validation) and asserts on the DB state:
/// organization membership rows, group pivot rows, and `role_bindings`.
@Suite("OIDC Identity Mapping Tests", .serialized, .postgresFixture)
final class OIDCIdentityMappingTests {

    // MARK: - Claim extraction (pure)

    /// Builds an unsigned JWT-shaped token with the given payload; the
    /// extractor only reads the payload segment.
    private func fakeToken(payload: [String: Any]) throws -> String {
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        let payloadPart = payloadData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJSUzI1NiJ9.\(payloadPart).c2ln"
    }

    @Test("extractGroupClaimValues reads a string array claim")
    func extractArrayClaim() throws {
        let token = try fakeToken(payload: ["sub": "u1", "groups": ["engineering", "admins"]])
        let values = try OIDCIdentityService.extractGroupClaimValues(idToken: token, claim: "groups")
        #expect(values == ["engineering", "admins"])
    }

    @Test("extractGroupClaimValues wraps a single string claim")
    func extractSingleStringClaim() throws {
        let token = try fakeToken(payload: ["roles": "admin"])
        let values = try OIDCIdentityService.extractGroupClaimValues(idToken: token, claim: "roles")
        #expect(values == ["admin"])
    }

    @Test("extractGroupClaimValues ignores non-string entries and missing claims")
    func extractMixedAndMissing() throws {
        let mixed = try fakeToken(payload: ["groups": ["a", 42, ["nested"], "b"]])
        let mixedValues = try OIDCIdentityService.extractGroupClaimValues(idToken: mixed, claim: "groups")
        #expect(mixedValues == ["a", "b"])

        let missing = try fakeToken(payload: ["sub": "u1"])
        let missingValues = try OIDCIdentityService.extractGroupClaimValues(idToken: missing, claim: "groups")
        #expect(missingValues.isEmpty)

        let null = try fakeToken(payload: ["groups": NSNull()])
        #expect(try OIDCIdentityService.extractGroupClaimValues(idToken: null, claim: "groups").isEmpty)

        let object = try fakeToken(payload: ["groups": ["unexpected": "shape"]])
        #expect(try OIDCIdentityService.extractGroupClaimValues(idToken: object, claim: "groups").isEmpty)
    }

    @Test("extractGroupClaimValues rejects malformed tokens")
    func extractMalformed() {
        #expect(throws: Abort.self) {
            _ = try OIDCIdentityService.extractGroupClaimValues(idToken: "not-a-jwt", claim: "groups")
        }
    }

    @Test("OIDC normalizes an email-shaped username claim and rejects invalid identity text")
    func jitIdentityGrammar() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: OIDCUserInfo(
                    subject: "normal", email: " alice@example.com ", emailVerified: false,
                    name: " Alice ", preferredUsername: " alice@example.com "),
                provider: provider, organization: org, groupValues: [])
            #expect(user.username == "alice")
            #expect(user.email == "alice@example.com")
            #expect(user.displayName == "Alice")
            for claim in [
                "bad/name", "other@", "another@@example.com", "oversized@" + String(repeating: "a", count: 3000),
            ] {
                await #expect(throws: Abort.self) {
                    _ = try await service.resolveUser(
                        userInfo: OIDCUserInfo(
                            subject: claim, email: nil, emailVerified: false,
                            name: "Invalid", preferredUsername: claim),
                        provider: provider, organization: org, groupValues: [])
                }
            }
            #expect(try await User.query(on: app.db).count() == 1)
        }
    }

    @Test("Two email-less OIDC users get distinct bounded identities")
    func emailLessUsers() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let first = try await service.resolveUser(
                userInfo: OIDCUserInfo(
                    subject: "same-prefix-first", email: nil, emailVerified: false, name: nil, preferredUsername: nil),
                provider: provider, organization: org, groupValues: [])
            let second = try await service.resolveUser(
                userInfo: OIDCUserInfo(
                    subject: "same-prefix-second", email: nil, emailVerified: false, name: nil, preferredUsername: nil),
                provider: provider, organization: org, groupValues: [])
            #expect(first.id != second.id)
            #expect(first.email != second.email)
            #expect(first.username != second.username)
            #expect(first.email.hasSuffix("@identity.invalid"))
            await #expect(throws: Abort.self) {
                _ = try await service.resolveUser(
                    userInfo: OIDCUserInfo(
                        subject: "spoofed", email: first.email, emailVerified: true,
                        name: "Spoofed", preferredUsername: "spoofed"),
                    provider: provider, organization: org, groupValues: [])
            }
            let reloaded = try #require(try await User.find(first.id, on: app.db))
            #expect(reloaded.oidcSubject == "same-prefix-first")
            #expect(first.currentOrganizationId == org.id)
            #expect(try UserController.validateUsername(first.username) == first.username)
        }
    }

    // MARK: - Harness

    /// Boots a test app with an org and a provider configured for claim
    /// mapping.
    private func withIdentityTestApp(
        groupsClaim: String? = "groups",
        groupMappings: (TestDataBuilder, Organization) async throws -> [OIDCGroupMapping] = { _, _ in [] },
        adminClaimValues: [String] = [],
        roleMappings: (TestDataBuilder, Organization) async throws -> [OIDCRoleMapping] = { _, _ in [] },
        defaultRoleID: (TestDataBuilder, Organization) async throws -> UUID? = { _, _ in nil },
        _ test: (Application, Organization, OIDCProvider, OIDCIdentityService) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "IdP Org")

            let provider = OIDCProvider(
                organizationID: org.id!,
                name: "Test IdP",
                clientID: "client",
                clientSecret: "secret",
                groupsClaim: groupsClaim,
                groupMappings: try await groupMappings(builder, org),
                adminClaimValues: adminClaimValues,
                roleMappings: try await roleMappings(builder, org),
                defaultRoleID: try await defaultRoleID(builder, org)
            )
            try await provider.save(on: app.db)

            let service = OIDCIdentityService(db: app.db, logger: app.logger)
            try await test(app, org, provider, service)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    private func userInfo(
        subject: String = "sub-1", email: String? = "jit@example.com", emailVerified: Bool = true
    ) -> OIDCUserInfo {
        OIDCUserInfo(
            subject: subject, email: email, emailVerified: emailVerified,
            name: "JIT User", preferredUsername: "jituser-\(subject)")
    }

    /// Create an org-owned custom role bindable at `orgID`.
    private func makeOrgRole(
        name: String, orgID: UUID, actions: [String] = ["vm:read"], on db: Database
    ) async throws -> IAMRoleDefinition {
        let id = UUID()
        let role = IAMRoleDefinition(
            id: id, name: name, ownerType: .organization, ownerID: orgID,
            cedarText: RoleDescriptor.canonicalPermitText(id: id, actions: actions),
            actions: actions, managed: false)
        try await role.save(on: db)
        return role
    }

    private func orgBindingRoles(_ userID: UUID, _ orgID: UUID, on db: Database) async throws -> [UUID] {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$principalID == userID)
            .filter(\.$nodeType == IAMNodeType.organization.rawValue)
            .filter(\.$nodeID == orgID)
            .all()
            .map(\.roleID)
    }

    // MARK: - JIT provisioning

    @Test("JIT user gets the provider's default role and an org role binding")
    func jitUsesDefaultRole() async throws {
        try await withIdentityTestApp(defaultRoleID: { _, _ in IAMRole.admin.seededID }) {
            app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!)
                .filter(\.$organization.$id == org.id!)
                .first()
            #expect(try await membership?.shownRole(on: app.db) == IAMRole.admin.seededID)

            // The admin role binding is written alongside the membership row —
            // without it the new user authenticates but every check denies.
            let bindings = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue)
                .filter(\.$principalID == user.id!)
                .filter(\.$nodeType == IAMNodeType.organization.rawValue)
                .filter(\.$nodeID == org.id!)
                .all()
            #expect(bindings.map(\.roleID) == [IAMRole.admin.seededID])
        }
    }

    @Test("JIT user with a matching admin claim value is provisioned as admin")
    func jitAdminClaimValue() async throws {
        try await withIdentityTestApp(adminClaimValues: ["strato-admins"]) {
            app, org, provider, service in
            let admin = try await service.resolveUser(
                userInfo: userInfo(subject: "sub-a", email: "a@example.com"),
                provider: provider, organization: org, groupValues: ["strato-admins", "other"])
            let adminMembership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == admin.id!)
                .first()
            #expect(try await adminMembership?.shownRole(on: app.db) == IAMRole.admin.seededID)

            let member = try await service.resolveUser(
                userInfo: userInfo(subject: "sub-b", email: "b@example.com"),
                provider: provider, organization: org, groupValues: ["other"])
            let memberMembership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == member.id!)
                .first()
            #expect(try await memberMembership?.shownRole(on: app.db) == nil)
        }
    }

    // MARK: - SCIM ↔ OIDC convergence

    @Test("OIDC subject matching a SCIM externalId resolves to the SCIM user and links the provider")
    func scimExternalIDLinksUser() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let scimUser = User(
                username: "scimuser", email: "scim@example.com", displayName: "SCIM User",
                source: .scim, scimProvisioned: true, scimOrganizationID: org.id)
            try await scimUser.save(on: app.db)
            try await TestDataBuilder(db: app.db).addUserToOrganization(user: scimUser, organization: org)
            try await SCIMExternalID.upsert(
                organizationID: org.id!, resourceType: .user,
                externalId: "idp-sub-42", internalId: scimUser.id!, on: app.db)

            let resolved = try await service.resolveUser(
                userInfo: userInfo(subject: "idp-sub-42", email: "different@example.com"),
                provider: provider, organization: org, groupValues: [])

            #expect(resolved.id == scimUser.id)
            #expect(resolved.oidcSubject == "idp-sub-42")
            #expect(resolved.$oidcProvider.id == provider.id)

            // No duplicate user was created for the identity.
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 1)

            // A later login resolves via the OIDC link directly.
            let again = try await service.resolveUser(
                userInfo: userInfo(subject: "idp-sub-42", email: nil),
                provider: provider, organization: org, groupValues: [])
            #expect(again.id == scimUser.id)
        }
    }

    @Test("SCIM externalId matching is skipped when the org has multiple providers")
    func scimExternalIDRequiresSoleProvider() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            // Second provider: subjects are no longer attributable to one
            // IdP, so a sub match must not log the caller into the SCIM
            // user's account.
            let other = OIDCProvider(
                organizationID: org.id!, name: "Other IdP", clientID: "other", clientSecret: "secret")
            try await other.save(on: app.db)

            let scimUser = User(
                username: "scimuser", email: "scim@example.com", displayName: "SCIM User",
                source: .scim, scimProvisioned: true, scimOrganizationID: org.id)
            try await scimUser.save(on: app.db)
            try await TestDataBuilder(db: app.db).addUserToOrganization(user: scimUser, organization: org)
            try await SCIMExternalID.upsert(
                organizationID: org.id!, resourceType: .user,
                externalId: "idp-sub-42", internalId: scimUser.id!, on: app.db)

            let resolved = try await service.resolveUser(
                userInfo: userInfo(subject: "idp-sub-42", email: "different@example.com"),
                provider: provider, organization: org, groupValues: [])

            // JIT-provisioned as a fresh user, not linked to the SCIM record.
            #expect(resolved.id != scimUser.id)
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 2)

            // A verified email match still converges the identities.
            let byEmail = try await service.resolveUser(
                userInfo: userInfo(subject: "sub-via-email", email: "scim@example.com"),
                provider: other, organization: org, groupValues: [])
            #expect(byEmail.id == scimUser.id)
        }
    }

    @Test("Neither verified email nor external ID links an account outside the provider's authority")
    func firstLinkRequiresSCIMOwnership() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let otherOrg = try await builder.createOrganization(name: "Other Org")
            let other = OIDCProvider(
                organizationID: otherOrg.id!, name: "Other IdP", clientID: "other", clientSecret: "secret")
            try await other.save(on: app.db)

            for name in ["local", "admin", "foreign", "unknown", "linked", "different-sub", "inactive", "removed"] {
                let owner = name == "foreign" ? otherOrg.id : org.id
                let user = User(
                    username: name, email: "\(name)@example.com", displayName: name,
                    source: name == "local" ? .local : .scim,
                    scimProvisioned: name != "local",
                    scimOrganizationID: ["local", "unknown"].contains(name) ? nil : owner,
                    scimActive: name != "inactive")
                if name == "linked" || name == "different-sub" {
                    user.linkToOIDCProvider(name == "linked" ? other.id! : provider.id!, subject: "original-\(name)")
                }
                try await user.save(on: app.db)
                if name == "admin" { try await user.makeSystemAdmin(on: app.db) }
                if name != "removed" {
                    try await builder.addUserToOrganization(user: user, organization: org)
                }

                // Exercise the email path first, then the sole-provider subject path.
                try await SCIMExternalID.upsert(
                    organizationID: org.id!, resourceType: .user,
                    externalId: "external-\(name)", internalId: user.id!, on: app.db)
                for info in [
                    userInfo(subject: "email-\(name)", email: user.email),
                    userInfo(subject: "external-\(name)", email: nil),
                ] {
                    let error = await #expect(throws: Abort.self) {
                        _ = try await service.resolveUser(
                            userInfo: info, provider: provider, organization: org, groupValues: [])
                    }
                    #expect(error?.status == .conflict)
                    let stored = try #require(try await User.find(user.id!, on: app.db))
                    #expect(stored.$oidcProvider.id == user.$oidcProvider.id)
                    #expect(stored.oidcSubject == user.oidcSubject)
                    #expect(stored.currentOrganizationId == user.currentOrganizationId)
                }
            }
        }
    }

    @Test("Legacy links on local accounts do not establish OIDC ownership")
    func legacyLocalLinkDenied() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let local = User(
                username: "local", email: "local@example.com", displayName: "Local",
                oidcProviderID: provider.id, oidcSubject: "legacy")
            try await local.save(on: app.db)
            let error = await #expect(throws: Abort.self) {
                _ = try await service.resolveUser(
                    userInfo: userInfo(subject: "legacy", email: nil),
                    provider: provider, organization: org, groupValues: [])
            }
            #expect(error?.status == .forbidden)
        }
    }

    @Test("An owned SCIM user without an external ID requires a verified email")
    func linkByVerifiedEmailOnly() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let user = User(
                username: "owned", email: "owned@example.com", displayName: "Owned",
                source: .scim, scimProvisioned: true, scimOrganizationID: org.id)
            try await user.save(on: app.db)
            try await TestDataBuilder(db: app.db).addUserToOrganization(user: user, organization: org)
            await #expect(throws: Abort.self) {
                _ = try await service.resolveUser(
                    userInfo: userInfo(email: user.email, emailVerified: false),
                    provider: provider, organization: org, groupValues: [])
            }
            let resolved = try await service.resolveUser(
                userInfo: userInfo(email: user.email), provider: provider, organization: org, groupValues: [])
            #expect(resolved.id == user.id)
            #expect(resolved.$oidcProvider.id == provider.id)
            #expect(resolved.currentOrganizationId == org.id)
        }
    }

    @Test("Concurrent first logins can only reuse an identical SCIM link", arguments: [false, true])
    func concurrentLink(sameSubject: Bool) async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let user = User(
                username: "concurrent", email: "concurrent@example.com", displayName: "Concurrent",
                source: .scim, scimProvisioned: true, scimOrganizationID: org.id)
            try await user.save(on: app.db)
            try await TestDataBuilder(db: app.db).addUserToOrganization(user: user, organization: org)
            let providerID = try provider.requireID()
            let orgID = try org.requireID()
            let winners = try await withThrowingTaskGroup(of: String?.self) { group in
                for subject in ["first", sameSubject ? "first" : "second"] {
                    let info = userInfo(subject: subject, email: user.email)
                    group.addTask {
                        let idp = try #require(try await OIDCProvider.find(providerID, on: app.db))
                        let organization = try #require(try await Organization.find(orgID, on: app.db))
                        do {
                            _ = try await service.resolveUser(
                                userInfo: info, provider: idp, organization: organization, groupValues: [])
                            return subject
                        } catch let error as Abort where error.status == .conflict {
                            return nil
                        }
                    }
                }
                return try await group.reduce(into: [String]()) { result, subject in
                    if let subject { result.append(subject) }
                }
            }
            #expect(winners.count == (sameSubject ? 2 : 1))
            let stored = try #require(try await User.find(user.id!, on: app.db))
            #expect(stored.$oidcProvider.id == providerID)
            #expect(stored.oidcSubject == winners.first)
            #expect(try await User.query(on: app.db).count() == 1)
        }
    }

    @Test("An unverified email does not link to or take over an existing account")
    func unverifiedEmailDoesNotLink() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let existing = User(
                username: "victim", email: "victim@example.com", displayName: "Victim")
            try await existing.save(on: app.db)
            try await TestDataBuilder(db: app.db).addUserToOrganization(user: existing, organization: org)

            // Same email but the IdP has NOT verified it: linking is refused, and
            // because the address is already taken the login is denied outright
            // (fail closed) rather than adopting or provisioning onto that account.
            await #expect(throws: (any Error).self) {
                _ = try await service.resolveUser(
                    userInfo: userInfo(subject: "attacker-sub", email: "victim@example.com", emailVerified: false),
                    provider: provider, organization: org, groupValues: [])
            }

            // The victim's account is untouched: no new identity was bound to it.
            let victim = try await User.find(existing.id!, on: app.db)
            #expect(victim?.$oidcProvider.id == nil)
        }
    }

    @Test("SCIM-deactivated users are denied login")
    func scimDeactivatedDenied() async throws {
        try await withIdentityTestApp { app, org, provider, service in
            let deactivated = User(
                username: "gone", email: "gone@example.com", displayName: "Gone", scimProvisioned: true,
                scimActive: false)
            try await deactivated.save(on: app.db)

            #expect(throws: Abort.self) {
                try service.enforceSCIMActive(deactivated)
            }

            let active = User(
                username: "here", email: "here@example.com", displayName: "Here", scimProvisioned: true,
                scimActive: true)
            try service.enforceSCIMActive(active)

            // Non-SCIM users are unaffected by the flag.
            let local = User(
                username: "local", email: "local@example.com", displayName: "Local", scimProvisioned: false,
                scimActive: false)
            try service.enforceSCIMActive(local)
        }
    }

    // MARK: - Group membership sync

    @Test("Mapped claim value adds the user to the group")
    func groupSyncAdds() async throws {
        var engineeringID: UUID!
        try await withIdentityTestApp(groupMappings: { builder, org in
            let engineering = try await builder.createGroup(
                name: "Engineering", description: "eng", organization: org)
            engineeringID = engineering.id!
            return [OIDCGroupMapping(claimValue: "idp-engineering", groupID: engineering.id!)]
        }) { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])

            try await service.syncGroupMemberships(
                user: user, provider: provider, organizationID: org.id!,
                groupValues: ["idp-engineering", "unrelated"])

            // The pivot row is what the Cedar evaluator reads for
            // group-derived access.
            let group = try await Group.find(engineeringID, on: app.db)
            let isMember = try await group!.hasMember(user.id!, on: app.db)
            #expect(isMember)
        }
    }

    @Test("Mapped group absent from claims is removed; unmapped groups are untouched")
    func groupSyncRemovesOnlyMapped() async throws {
        var mappedID: UUID!
        try await withIdentityTestApp(groupMappings: { builder, org in
            let mapped = try await builder.createGroup(
                name: "Mapped", description: "idp-managed", organization: org)
            mappedID = mapped.id!
            return [OIDCGroupMapping(claimValue: "idp-mapped", groupID: mapped.id!)]
        }) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let manual = try await builder.createGroup(
                name: "Manual", description: "manually managed", organization: org)

            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])

            let mapped = try await Group.find(mappedID, on: app.db)
            try await mapped!.addMember(user.id!, on: app.db)
            try await manual.addMember(user.id!, on: app.db)

            // Token no longer carries the mapped claim value.
            try await service.syncGroupMemberships(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])

            let stillMapped = try await mapped!.hasMember(user.id!, on: app.db)
            #expect(!stillMapped)
            let stillManual = try await manual.hasMember(user.id!, on: app.db)
            #expect(stillManual)
        }
    }

    @Test("Clearing groupsClaim disables mapping: no removals or demotions from empty claims")
    func unsetGroupsClaimDisablesMapping() async throws {
        // Mappings and admin claim values remain saved, but the groups claim
        // is cleared — the token never carries values, and that must not be
        // read as "the user lost every mapped group and the admin role".
        var mappedID: UUID!
        try await withIdentityTestApp(
            groupsClaim: nil,
            groupMappings: { builder, org in
                let mapped = try await builder.createGroup(
                    name: "Mapped", description: "idp-managed", organization: org)
                mappedID = mapped.id!
                return [OIDCGroupMapping(claimValue: "idp-mapped", groupID: mapped.id!)]
            },
            adminClaimValues: ["strato-admins"]
        ) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "keeper", email: "keeper@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            // A second admin, so it's the groupsClaim guard (not the
            // last-admin guard) keeping the role below.
            let other = try await builder.createUser(username: "otheradmin", email: "otheradmin@example.com")
            try await builder.addUserToOrganization(user: other, organization: org, role: "admin")

            let mapped = try await Group.find(mappedID, on: app.db)
            try await mapped!.addMember(user.id!, on: app.db)

            try await service.syncGroupMemberships(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])
            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])

            let stillMember = try await mapped!.hasMember(user.id!, on: app.db)
            #expect(stillMember)
            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == IAMRole.admin.seededID)
        }
    }

    @Test("A user removed from the org gains no group memberships from claims")
    func groupSyncSkipsNonMembers() async throws {
        // Removal from the org deletes the UserOrganization row but keeps the
        // OIDC link, so the user still resolves on a later login. Their
        // claims must not re-grant org group memberships (which carry
        // project permissions through group role bindings).
        var mappedID: UUID!
        try await withIdentityTestApp(groupMappings: { builder, org in
            let mapped = try await builder.createGroup(
                name: "Mapped", description: "idp-managed", organization: org)
            mappedID = mapped.id!
            return [OIDCGroupMapping(claimValue: "idp-mapped", groupID: mapped.id!)]
        }) { app, org, provider, service in
            // OIDC-linked user with no UserOrganization row for this org.
            let removed = User(
                username: "removed", email: "removed@example.com", displayName: "Removed", oidcProviderID: provider.id!,
                oidcSubject: "sub-removed")
            try await removed.save(on: app.db)

            try await service.syncGroupMemberships(
                user: removed, provider: provider, organizationID: org.id!, groupValues: ["idp-mapped"])

            let mapped = try await Group.find(mappedID, on: app.db)
            let isMember = try await mapped!.hasMember(removed.id!, on: app.db)
            #expect(!isMember)
        }
    }

    @Test("Mapping to a deleted group is skipped without failing the login")
    func groupSyncSkipsMissingGroup() async throws {
        try await withIdentityTestApp(groupMappings: { _, _ in
            [OIDCGroupMapping(claimValue: "ghost", groupID: UUID())]
        }) { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])
            try await service.syncGroupMemberships(
                user: user, provider: provider, organizationID: org.id!, groupValues: ["ghost"])
        }
    }

    // MARK: - Org role reconciliation

    @Test("Admin claim value promotes an existing member; losing it demotes back")
    func roleReconcilePromoteAndDemote() async throws {
        try await withIdentityTestApp(adminClaimValues: ["strato-admins"]) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            // A standing admin so the last-admin guard never trips here.
            let standing = try await builder.createUser(username: "standing", email: "standing@example.com")
            try await builder.addUserToOrganization(user: standing, organization: org, role: "admin")

            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])

            func adminBindingCount() async throws -> Int {
                try await RoleBinding.query(on: app.db)
                    .filter(\.$principalType == IAMPrincipalType.user.rawValue)
                    .filter(\.$principalID == user.id!)
                    .filter(\.$roleID == IAMRole.admin.seededID)
                    .filter(\.$nodeType == IAMNodeType.organization.rawValue)
                    .filter(\.$nodeID == org.id!)
                    .count()
            }

            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: ["strato-admins"])
            let promoted = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await promoted?.shownRole(on: app.db) == IAMRole.admin.seededID)

            // The admin binding is written alongside the mirror-row update.
            let bindingsAfterPromotion = try await adminBindingCount()
            #expect(bindingsAfterPromotion == 1)

            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])
            let demoted = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await demoted?.shownRole(on: app.db) == nil)

            // Demotion revokes the binding again (bare membership has none).
            let bindingsAfterDemotion = try await adminBindingCount()
            #expect(bindingsAfterDemotion == 0)
        }
    }

    @Test("Role reconciliation is a no-op when no admin claim values are configured")
    func roleReconcileOptIn() async throws {
        try await withIdentityTestApp(adminClaimValues: []) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "manual", email: "manual@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")

            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == IAMRole.admin.seededID)
        }
    }

    @Test("The organization's last usable admin is never demoted by claim mapping")
    func roleReconcileLastAdminGuard() async throws {
        try await withIdentityTestApp(adminClaimValues: ["strato-admins"]) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "lastadmin", email: "last@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: "member")
            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: ["strato-admins"])

            // Other admins exist but none can sign in: one disabled by SSF,
            // one deactivated via SCIM. They must not count as available
            // admins, or demoting `user` locks the org out.
            let disabled = try await builder.createUser(username: "ssfdisabled", email: "ssf@example.com")
            disabled.disabledAt = Date()
            try await disabled.save(on: app.db)
            try await builder.addUserToOrganization(user: disabled, organization: org, role: "admin")

            let deactivated = User(
                username: "scimgone", email: "scimgone@example.com", displayName: "Gone", scimProvisioned: true,
                scimActive: false)
            try await deactivated.save(on: app.db)
            try await builder.addUserToOrganization(user: deactivated, organization: org, role: "admin")

            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == IAMRole.admin.seededID)

            // With a usable second admin, the demotion proceeds.
            let usable = try await builder.createUser(username: "usableadmin", email: "usable@example.com")
            try await builder.addUserToOrganization(user: usable, organization: org, role: "admin")
            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])
            let demoted = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await demoted?.shownRole(on: app.db) == nil)
        }
    }

    @Test("Sign-in leaves what someone gave a person by hand")
    func manualAccessStays() async throws {
        try await withIdentityTestApp(adminClaimValues: ["strato-admins"]) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let standing = try await builder.createUser(username: "standing", email: "standing@example.com")
            try await builder.addUserToOrganization(user: standing, organization: org, role: "admin")
            let user = try await builder.createUser(username: "both", email: "both@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: "viewer")

            for (groups, roles) in [
                (["strato-admins"], [IAMRole.admin, .viewer]), ([], [.viewer]), (["strato-admins"], [.admin, .viewer]),
            ] {
                for _ in 1...2 {
                    try await service.reconcileOrganizationRole(
                        user: user, provider: provider, organizationID: org.id!, groupValues: groups)
                    #expect(
                        try await Set(orgBindingRoles(user.id!, org.id!, on: app.db)) == Set(roles.map(\.seededID)))
                }
            }
            let made = try await AccessPolicy.query(on: app.db).filter(\.$origin == .signIn).all()
            #expect(made.map(\.originRef) == [provider.id!.uuidString])
        }
    }

    @Test("A role from before policies counts as sign-in's when its person signs in through a mapping provider")
    func rolesFromBeforePolicies() async throws {
        try await withIdentityTestApp(adminClaimValues: ["strato-admins"]) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let giver = try await builder.createUser(username: "giver", email: "giver@example.com")
            let linked = User(
                username: "linked", email: "linked@example.com", displayName: "Linked", oidcProviderID: provider.id!,
                oidcSubject: "sub-linked")
            try await linked.save(on: app.db)
            let local = try await builder.createUser(username: "local", email: "local@example.com")
            func add(_ user: User, _ role: IAMRole, by creator: User?) async throws -> RoleBinding {
                let binding = RoleBinding(
                    principalType: .user, principalID: user.id!, roleID: role.seededID, nodeType: .organization,
                    nodeID: org.id!, createdBy: creator?.id)
                try await binding.save(on: app.db)
                return binding
            }
            let mapped = try await add(linked, .admin, by: nil)
            let given = try await add(linked, .viewer, by: giver)
            let bootstrapped = try await add(local, .admin, by: nil)
            #expect(try await PolicyLinker.linkBindings(on: app.db, logger: app.logger) == 3)

            func policy(of binding: RoleBinding) async throws -> AccessPolicy {
                let row = try #require(try await RoleBinding.find(binding.id, on: app.db))
                return try #require(try await AccessPolicy.find(row.policyID, on: app.db))
            }
            func expectOnlyMappedIsMarked() async throws {
                let signIn = try await policy(of: mapped)
                #expect(signIn.origin == .signIn && signIn.originRef == provider.id!.uuidString)
                #expect(try await policy(of: given).origin == .manual)
                #expect(try await policy(of: bootstrapped).origin == .manual)
            }
            try await expectOnlyMappedIsMarked()

            // A build before the mark made all of them the same.
            func unmark(revision: Int) async throws {
                try await AccessPolicy.query(on: app.db).set(\.$origin, to: .manual).set(\.$originRef, to: nil)
                    .set(\.$revision, to: revision).update()
            }
            try await unmark(revision: 1)
            try await MarkSignInPolicies().prepare(on: app.db)
            try await expectOnlyMappedIsMarked()
            // Unless somebody has changed it since.
            try await unmark(revision: 2)
            try await MarkSignInPolicies().prepare(on: app.db)
            #expect(try await policy(of: mapped).origin == .manual)

            // What sign-in made in that build only lacks its provider.
            let made = try await policy(of: mapped)
            made.origin = .signIn
            try await made.save(on: app.db)
            #expect(try await SignInPolicies.kept(among: [made], on: app.db).isEmpty)
            try await MarkSignInPolicies().prepare(on: app.db)
            let marked = try await policy(of: mapped)
            #expect(marked.originRef == provider.id!.uuidString)
            #expect(try await SignInPolicies.kept(among: [marked], on: app.db) == [try marked.requireID()])
        }
    }

    // MARK: - Custom-role claim mapping (issue #611)

    @Test("A role mapping provisions a JIT user with the mapped custom role and binds it")
    func jitRoleMappingCustomRole() async throws {
        var auditorID: UUID!
        try await withIdentityTestApp(roleMappings: { builder, org in
            let auditor = try await self.makeOrgRole(name: "auditor", orgID: org.id!, on: builder.db)
            auditorID = auditor.id!
            return [OIDCRoleMapping(claimValue: "idp-auditors", roleID: auditor.id!)]
        }) { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org,
                groupValues: ["idp-auditors", "unrelated"])

            // Membership metadata and the authoritative binding name the same role id.
            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == auditorID)
            let bindings = try await orgBindingRoles(user.id!, org.id!, on: app.db)
            #expect(bindings == [auditorID])
        }
    }

    @Test("A custom-role default role provisions and binds that role when no claim matches")
    func jitDefaultRoleCustomRole() async throws {
        var auditorID: UUID!
        try await withIdentityTestApp(defaultRoleID: { builder, org in
            let auditor = try await self.makeOrgRole(name: "auditor", orgID: org.id!, on: builder.db)
            auditorID = auditor.id!
            return auditor.id!
        }) { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: [])

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == auditorID)
            let bindings = try await orgBindingRoles(user.id!, org.id!, on: app.db)
            #expect(bindings == [auditorID])
        }
    }

    @Test("Role mappings drive reconciliation without admin claim values, and reset to default when the claim is lost")
    func reconcileCustomRoleAndBack() async throws {
        var auditorID: UUID!
        try await withIdentityTestApp(roleMappings: { builder, org in
            let auditor = try await self.makeOrgRole(name: "auditor", orgID: org.id!, on: builder.db)
            auditorID = auditor.id!
            return [OIDCRoleMapping(claimValue: "idp-auditors", roleID: auditor.id!)]
        }) { app, org, provider, service in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "member1", email: "member1@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: "member")

            // Claim present → promoted to the custom role, with a matching binding.
            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: ["idp-auditors"])
            var membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == auditorID)
            #expect(try await orgBindingRoles(user.id!, org.id!, on: app.db) == [auditorID])

            // Claim lost → reset to the provider default (bare "member"), binding revoked.
            try await service.reconcileOrganizationRole(
                user: user, provider: provider, organizationID: org.id!, groupValues: [])
            membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == nil)
            #expect(try await orgBindingRoles(user.id!, org.id!, on: app.db).isEmpty)
        }
    }

    @Test("An admin claim value takes precedence over a matching role mapping")
    func adminClaimBeatsRoleMapping() async throws {
        try await withIdentityTestApp(
            adminClaimValues: ["strato-admins"],
            roleMappings: { builder, org in
                let auditor = try await self.makeOrgRole(name: "auditor", orgID: org.id!, on: builder.db)
                return [OIDCRoleMapping(claimValue: "idp-auditors", roleID: auditor.id!)]
            }
        ) { app, org, provider, service in
            // Token carries both the admin claim value and the role-mapped value.
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org,
                groupValues: ["strato-admins", "idp-auditors"])

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == IAMRole.admin.seededID)
            #expect(try await orgBindingRoles(user.id!, org.id!, on: app.db) == [IAMRole.admin.seededID])
        }
    }

    @Test("A role mapping to a deleted role falls back to the default without failing login")
    func roleMappingToMissingRoleFallsBack() async throws {
        try await withIdentityTestApp(roleMappings: { _, _ in
            [OIDCRoleMapping(claimValue: "idp-auditors", roleID: UUID())]
        }) { app, org, provider, service in
            let user = try await service.resolveUser(
                userInfo: userInfo(), provider: provider, organization: org, groupValues: ["idp-auditors"])

            // Fell back to bare membership; no binding, and no crash.
            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).first()
            #expect(try await membership?.shownRole(on: app.db) == nil)
            #expect(try await orgBindingRoles(user.id!, org.id!, on: app.db).isEmpty)
        }
    }
}

extension Group {
    fileprivate func hasMember(_ userID: UUID, on db: any Database) async throws -> Bool {
        try await UserGroup.query(on: db)
            .filter(\.$group.$id == requireID()).filter(\.$user.$id == userID).count() > 0
    }
}
