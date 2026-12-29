import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

// MARK: - Fixtures

private struct SCIMProvisioningFixture {
    let organization: Organization
    let rawToken: String
}

/// An org plus an active SCIM provisioning token, the way the token-management
/// API would mint one (only the hash is stored; the raw value is what an IdP
/// sends as a bearer token).
private func makeSCIMFixture(
    _ app: Application, orgName: String = "SCIM Org", username: String = "scimadmin"
) async throws -> SCIMProvisioningFixture {
    let builder = TestDataBuilder(db: app.db)
    let user = try await builder.createUser(username: username, email: "\(username)@example.com")
    let org = try await builder.createOrganization(name: orgName)
    try await builder.addUserToOrganization(user: user, organization: org, role: "admin")

    let rawToken = SCIMToken.generateToken()
    let token = SCIMToken(
        organizationID: org.id!,
        name: "IdP provisioning",
        tokenHash: SCIMToken.hashToken(rawToken),
        tokenPrefix: SCIMToken.extractPrefix(rawToken),
        createdByID: user.id!
    )
    try await token.save(on: app.db)

    return SCIMProvisioningFixture(organization: org, rawToken: rawToken)
}

// MARK: - Middleware-stack integration tests

/// End-to-end requests against the SCIM data plane through the full middleware
/// stack (session authenticator, AuthorizationMiddleware, …). IdP provisioning
/// requests carry only an org-scoped `scim_` bearer token — no user session —
/// so these tests pin the middleware exemption that lets them reach the
/// controller, where the token is actually verified.
@Suite("SCIM Provisioning Integration Tests", .serialized, .postgresFixture)
struct SCIMProvisioningIntegrationTests {

    /// Distinguishes a handler-level rejection (SCIM error document) from a
    /// AuthorizationMiddleware rejection (Vapor's generic `{"error":true,…}`
    /// body synthesized from the thrown Abort).
    private let scimErrorSchema = "urn:ietf:params:scim:api:messages:2.0:Error"

    @Test("Legacy identity data cannot block SCIM offboarding", arguments: [false, true])
    func legacyOffboarding(put: Bool) async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let builder = TestDataBuilder(db: app.db)
            let user = User(
                username: "legacy-user", email: "legacy@example.com", displayName: "Legacy",
                source: .scim, scimProvisioned: true, scimOrganizationID: fixture.organization.id)
            try await user.save(on: app.db)
            try await builder.addUserToOrganization(user: user, organization: fixture.organization, role: "member")
            let token = try await user.generateAPIKey(on: app.db)
            let userID = try user.requireID()
            let sql = try #require(app.db as? any SQLDatabase)
            // Historic grammar violations fit the forward migration's length constraints.
            try await sql.raw(
                "UPDATE users SET username = 'person@example.com', email = 'legacy@localhost', display_name = '   ' WHERE id = \(bind: userID)"
            ).run()
            let path = "/organizations/\(fixture.organization.id!)/scim/v2/Users/\(userID)"
            let payload =
                put
                ? "{\"schemas\":[\"urn:ietf:params:scim:schemas:core:2.0:User\"],\"userName\":\"person@example.com\",\"displayName\":\"   \",\"emails\":[{\"value\":\"legacy@localhost\",\"primary\":true}],\"active\":false}"
                : "{\"schemas\":[\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],\"Operations\":[{\"op\":\"replace\",\"path\":\"active\",\"value\":false}]}"
            for _ in 0..<2 {
                try await app.test(put ? .PUT : .PATCH, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
                    req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                    req.body = ByteBufferAllocator().buffer(string: payload)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }
            let disabled = try #require(try await User.find(userID, on: app.db))
            #expect(!disabled.scimActive)
            #expect(disabled.disabledAt != nil)
            #expect(disabled.sessionEpoch == user.sessionEpoch + 1)
            #expect(disabled.username == "person@example.com")
            #expect(disabled.email == "legacy@localhost")
            #expect(disabled.displayName == "   ")
            try await app.test(.GET, "/api/users/me/passkeys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            // Actual changes are validated independently of unrelated legacy data.
            for (field, value, expected) in [
                ("userName", "new/bad", HTTPStatus.badRequest),
                ("displayName", "  ", .badRequest),
                ("emails", "bad-email", .badRequest),
                ("userName", " scimadmin ", .conflict),
                ("userName", " repaired-user ", .ok),
            ] {
                let replacement: Any = field == "emails" ? [["value": value, "primary": true]] : value
                let data = try JSONSerialization.data(withJSONObject: [
                    "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
                    "Operations": [["op": "replace", "path": field, "value": replacement]],
                ])
                try await app.test(.PATCH, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
                    req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                    req.body = ByteBufferAllocator().buffer(bytes: data)
                } afterResponse: { res in
                    #expect(res.status == expected)
                    if expected == .badRequest { #expect(res.body.string.contains("invalidValue")) }
                }
            }
            let repaired = try #require(try await User.find(userID, on: app.db))
            #expect(repaired.username == "repaired-user")
            #expect(repaired.email == "legacy@localhost")
            #expect(repaired.displayName == "   ")
            #expect(!repaired.scimActive)
            #expect(repaired.disabledAt != nil)
            #expect(repaired.sessionEpoch == disabled.sessionEpoch)

        }
    }

    @Test("SCIM rejects malformed identities with protocol invalidValue errors")
    func invalidIdentity() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString
            for name in ["bad/name", String(repeating: "a", count: 3000)] {
                let payload = "{\"schemas\":[\"urn:ietf:params:scim:schemas:core:2.0:User\"],\"userName\":\"\(name)\"}"
                try await app.test(.POST, "/organizations/\(orgID)/scim/v2/Users") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
                    req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                    req.body = ByteBufferAllocator().buffer(string: payload)
                } afterResponse: { res in
                    #expect(res.status == .badRequest)
                    #expect(res.body.string.contains("invalidValue"))
                }
            }
        }
    }

    @Test("Valid scim_ token lists users through the full middleware stack")
    func validTokenListsUsers() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            try await app.test(.GET, "/organizations/\(orgID)/scim/v2/Users") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let contentType = res.headers.first(name: .contentType) ?? ""
                #expect(contentType.contains("application/scim+json"))
                let body = res.body.string
                #expect(body.contains("urn:ietf:params:scim:api:messages:2.0:ListResponse"))
            }
        }
    }

    @Test("Valid scim_ token provisions a user via POST /Users")
    func validTokenCreatesUser() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            let createBody = """
                {
                    "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"],
                    "userName": "provisioned.by.idp",
                    "displayName": "Provisioned User",
                    "emails": [{"value": "provisioned@example.com", "primary": true}],
                    "active": true
                }
                """

            try await app.test(.POST, "/organizations/\(orgID)/scim/v2/Users") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
                req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                req.body = ByteBufferAllocator().buffer(string: createBody)
            } afterResponse: { res in
                #expect(res.status == .created)
            }

            let created = try await User.query(on: app.db)
                .filter(\.$username == "provisioned.by.idp")
                .first()
            let createdUser = try #require(created)
            #expect(createdUser.scimProvisioned == true)
            #expect(createdUser.scimOrganizationID == fixture.organization.id)

            let membership = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == createdUser.id!)
                .filter(\.$organization.$id == fixture.organization.id!)
                .first()
            #expect(membership != nil)
        }
    }

    @Test(
        "SCIM writes require a matching owner and a non-admin account",
        arguments: [
            "unknown", "foreign", "admin",
        ])
    func onlyProvisioningOrganizationCanModifyOwnedUser(provenance: String) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let owner = try await builder.createOrganization(name: "Owner")
            let second = try await makeSCIMFixture(app)
            let user = User(
                username: "owned", email: "owned@example.com", displayName: "Owned", source: .scim,
                scimProvisioned: true,
                scimOrganizationID: provenance == "admin"
                    ? second.organization.id : (provenance == "foreign" ? owner.id : nil))
            try await user.save(on: app.db)
            if provenance == "admin" { try await user.makeSystemAdmin(on: app.db) }
            for org in [owner, second.organization] {
                try await builder.addUserToOrganization(user: user, organization: org)
            }
            let path = "/organizations/\(second.organization.id!)/scim/v2/Users/\(user.id!)"
            for method in [HTTPMethod.PUT, .PATCH, .DELETE] {
                try await app.test(method, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: second.rawToken)
                    req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                    if method == .PATCH {
                        req.body = ByteBufferAllocator().buffer(
                            string: """
                                {"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
                                 "Operations":[{"op":"replace","path":"active","value":false}]}
                                """)
                    } else if method == .PUT {
                        req.body = ByteBufferAllocator().buffer(
                            string: """
                                {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],
                                 "userName":"owned","emails":[{"value":"new@example.com"}]}
                                """)
                    }
                } afterResponse: { res in
                    if provenance == "unknown" {
                        #expect(res.status == .conflict)
                        #expect(res.body.string.contains("no verified provisioning organization"))
                    } else {
                        #expect(res.status == .notFound)
                    }
                }
            }
            let stored = try #require(try await User.find(user.id!, on: app.db))
            #expect(stored.email == user.email)
            #expect(stored.scimActive)
            #expect(stored.scimOrganizationID == user.scimOrganizationID)
            #expect(stored.disabledAt == nil)
            #expect(stored.sessionEpoch == user.sessionEpoch)
            let memberships = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.id!).count()
            #expect(memberships == 2)
        }
    }

    @Test("Missing bearer token is rejected by the SCIM handler, not the session middleware")
    func missingTokenRejectedByHandler() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            try await app.test(.GET, "/organizations/\(orgID)/scim/v2/Users") { _ in
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
                let body = res.body.string
                #expect(body.contains(self.scimErrorSchema))
            }
        }
    }

    @Test("A scim_ token scoped to a different organization is rejected")
    func crossOrganizationTokenRejected() async throws {
        try await withTestApp { app in
            let orgA = try await makeSCIMFixture(app, orgName: "Org A", username: "scimadmina")
            let orgB = try await makeSCIMFixture(app, orgName: "Org B", username: "scimadminb")
            let orgAID = orgA.organization.id!.uuidString

            try await app.test(.GET, "/organizations/\(orgAID)/scim/v2/Users") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: orgB.rawToken)
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
                let body = res.body.string
                #expect(body.contains(self.scimErrorSchema))
            }
        }
    }

    @Test("A revoked scim_ token is rejected")
    func revokedTokenRejected() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            let token = try #require(
                try await SCIMToken.query(on: app.db)
                    .filter(\.$tokenHash == SCIMToken.hashToken(fixture.rawToken))
                    .first()
            )
            token.isActive = false
            try await token.save(on: app.db)

            try await app.test(.GET, "/organizations/\(orgID)/scim/v2/Users") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.rawToken)
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
                let body = res.body.string
                #expect(body.contains(self.scimErrorSchema))
            }
        }
    }

    /// RFC 7644 §3.12 specifies `status` as the HTTP status code expressed as a
    /// JSON *string*. The controller's own pre-processor errors used to emit it
    /// as a JSON number, which a strict client cannot decode — and this is
    /// invisible to any test that only checks the HTTP status code.
    @Test("Pre-processor SCIM errors carry `status` as a JSON string")
    func preProcessorErrorsUseStringStatus() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            // 401: no bearer token.
            try await app.test(.GET, "/organizations/\(orgID)/scim/v2/Users") { _ in
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
                let status = try scimErrorStatus(res.body.string)
                #expect(status as? String == "401")
            }

            // 400: malformed organization id.
            try await app.test(.GET, "/organizations/not-a-uuid/scim/v2/Users") { _ in
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                let status = try scimErrorStatus(res.body.string)
                #expect(status as? String == "400")
            }

            // 404: well-formed but unknown organization.
            try await app.test(.GET, "/organizations/\(UUID().uuidString)/scim/v2/Users") { _ in
            } afterResponse: { res in
                #expect(res.status == .notFound)
                let status = try scimErrorStatus(res.body.string)
                #expect(status as? String == "404")
            }
        }
    }

    /// The raw `status` member of a SCIM error document, undecoded, so the test
    /// can assert its JSON type rather than its rendered value.
    private func scimErrorStatus(_ body: String) throws -> Any {
        let data = Data(body.utf8)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let json = try #require(object)
        #expect(json["schemas"] as? [String] == [self.scimErrorSchema])
        return try #require(json["status"])
    }

    @Test("SCIM token management API is still session-guarded")
    func tokenManagementStillGuarded() async throws {
        try await withTestApp { app in
            let fixture = try await makeSCIMFixture(app)
            let orgID = fixture.organization.id!.uuidString

            // The carve-out is for /scim/v2/** only: the token-management API
            // under /settings/scim-tokens must still demand a user session.
            try await app.test(.GET, "/organizations/\(orgID)/settings/scim-tokens") { _ in
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
                let body = res.body.string
                #expect(!body.contains(self.scimErrorSchema))
            }
        }
    }
}
