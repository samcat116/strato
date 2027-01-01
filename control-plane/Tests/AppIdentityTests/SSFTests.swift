import Crypto
import Fluent
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SwiftSSF
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

// MARK: - SET crafting helpers

/// Base64url-encode without padding (JWT segment encoding).
private func base64url(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// Craft an unsigned Security Event Token. Only parses when the app runs
/// with SSF_ALLOW_UNVERIFIED_TOKENS (honored under .testing only).
private func makeUnsignedSET(
    iss: String,
    events: [String: [String: Any]],
    subID: [String: Any]? = nil,
    jti: String = UUID().uuidString
) throws -> String {
    let header: [String: Any] = ["alg": "none", "typ": "secevent+jwt"]
    var payload: [String: Any] = [
        "iss": iss,
        "jti": jti,
        "iat": Int(Date().timeIntervalSince1970),
        "events": events,
    ]
    if let subID {
        payload["sub_id"] = subID
    }
    let headerData = try JSONSerialization.data(withJSONObject: header)
    let payloadData = try JSONSerialization.data(withJSONObject: payload)
    return "\(base64url(headerData)).\(base64url(payloadData)).\(base64url(Data("sig".utf8)))"
}

private let secEventMediaType = HTTPMediaType(type: "application", subType: "secevent+jwt")

private let sessionRevokedType = "https://schemas.openid.net/secevent/caep/event-type/session-revoked"
private let credentialCompromiseType = "https://schemas.openid.net/secevent/risc/event-type/credential-compromise"
private let accountDisabledType = "https://schemas.openid.net/secevent/risc/event-type/account-disabled"
private let accountEnabledType = "https://schemas.openid.net/secevent/risc/event-type/account-enabled"

// MARK: - Shared fixtures

/// - Parameter allowUnverifiedTokens: lets tests deliver unsigned SETs without
///   standing up a JWKS-serving mock transmitter; honored only under .testing.
private func withSSFApp(
    allowUnverifiedTokens: Bool = true, _ test: (Application) async throws -> Void
) async throws {
    try await withTestApp(
        configureApp: { app in
            let settings = [
                "SSF_ALLOW_UNVERIFIED_TOKENS": "\(allowUnverifiedTokens)",
                "SSF_TRANSMITTER_ALLOWED_SUFFIXES": ".example.com",
            ]
            try await configure(
                app, environmentVariables: ProcessInfo.processInfo.environment.merging(settings) { $1 })
        }, test)
}

private struct SSFFixture {
    let user: User
    let organization: Organization
    let stream: SSFStream
    let pushToken: String
    let apiToken: String
}

/// A user + org + registered-enough push stream, wired the way the push
/// endpoint expects (hashed bearer token, push delivery, enabled).
private func makePushFixture(
    _ app: Application, transmitterURL: String = "https://idp.example.com"
) async throws -> SSFFixture {
    let builder = TestDataBuilder(db: app.db)
    let org = try await builder.createOrganization(name: "SSF Org")
    let user = User(
        username: "ssfuser", email: "ssf@example.com", displayName: "SSF User",
        source: .scim, scimProvisioned: true, scimOrganizationID: org.id)
    try await user.save(on: app.db)
    try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
    let apiToken = try await user.generateAPIKey(on: app.db)

    let stream = SSFStream(
        organizationID: org.id!,
        name: "IdP events",
        transmitterURL: transmitterURL,
        deliveryMethod: .push,
        createdByID: user.id!
    )
    let pushToken = SSFStream.generatePushToken()
    stream.pushTokenHash = SSFStream.hashPushToken(pushToken)
    stream.pushTokenPrefix = SSFStream.extractPushTokenPrefix(pushToken)
    stream.remoteStreamID = "remote-stream-1"
    try await stream.save(on: app.db)

    return SSFFixture(
        user: user, organization: org, stream: stream, pushToken: pushToken, apiToken: apiToken)
}

// MARK: - Push delivery endpoint

@Suite("SSF Push Delivery Tests", .serialized, .postgresFixture)
final class SSFPushDeliveryTests {
    private func deliver(
        _ app: Application,
        streamID: UUID,
        token: String?,
        body: String,
        contentType: HTTPMediaType = secEventMediaType,
        expect status: HTTPResponseStatus
    ) async throws {
        try await app.test(.POST, "/ssf/events/\(streamID.uuidString)") { req in
            if let token {
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            }
            req.headers.contentType = contentType
            req.body = ByteBufferAllocator().buffer(string: body)
        } afterResponse: { res in
            #expect(res.status == status)
        }
    }

    @Test(
        "Only the provisioning organization can revoke CLI sessions",
        arguments: [
            sessionRevokedType, credentialCompromiseType, accountDisabledType,
            "https://schemas.openid.net/secevent/risc/event-type/sessions-revoked",
        ])
    func scopedRevocation(event: String) async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let builder = TestDataBuilder(db: app.db)
            let local = try await builder.createUser()
            try await builder.addUserToOrganization(user: local, organization: fixture.organization)
            let otherOrg = try await builder.createOrganization(name: "Other directory")
            let foreign = User(
                username: "foreign", email: "foreign@example.com", displayName: "Foreign",
                source: .scim, scimProvisioned: true, scimOrganizationID: otherOrg.id)
            try await foreign.save(on: app.db)
            try await builder.addUserToOrganization(user: foreign, organization: fixture.organization)

            for user in [local, foreign, fixture.user] {
                let session = try await makeIdentityTestSession(for: user, on: app.db).session
                let set = try makeUnsignedSET(
                    iss: "https://idp.example.com", events: [event: [:]],
                    subID: ["format": "opaque", "id": try user.requireID().uuidString])
                try await self.deliver(
                    app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set, expect: .accepted)
                let saved = try #require(try await CLISession.find(session.id, on: app.db))
                let account = try #require(try await User.find(user.id, on: app.db))
                let owned = user.id == fixture.user.id
                #expect(saved.isRevoked == owned)
                #expect(account.sessionEpoch == (owned ? 1 : 0))
                #expect((account.disabledAt != nil) == (owned && event == accountDisabledType))
            }
        }
    }

    @Test(
        "Reject disallowed SSF metadata before using any endpoint",
        arguments: [
            "configuration_endpoint", "status_endpoint", "verification_endpoint", "jwks_uri",
            "add_subject_endpoint", "remove_subject_endpoint",
        ])
    func metadataIsValidated(field: String) async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let client = FakeIdPClient(on: app.eventLoopGroup.next())
            app.clients.use { _ in client }
            client.stub(
                urlContaining: "/.well-known/ssf-configuration",
                json: """
                    {"issuer":"https://idp.example.com","\(field)":"https://outside.invalid/endpoint"}
                    """)
            await #expect(throws: Abort.self) {
                _ = try await app.ssf.streamStatus(of: fixture.stream)
            }
            #expect(client.requests.count == 1)
        }
    }

    @Test("Discovery and management use the guarded transport and reuse validated metadata")
    func guardedManagement() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let client = FakeIdPClient(on: app.eventLoopGroup.next())
            app.clients.use { _ in client }
            client.stub(
                urlContaining: "/.well-known/ssf-configuration",
                json: """
                    {"issuer":"https://idp.example.com","status_endpoint":"https://api.example.com/status",
                    "verification_endpoint":"https://api.example.com/verify"}
                    """)
            client.stub(
                urlContaining: "/status?stream_id=remote-stream-1",
                json: #"{"stream_id":"remote-stream-1","status":"enabled"}"#)
            client.stub(urlContaining: "/verify", status: .noContent, json: "")
            let status = try await app.ssf.streamStatus(of: fixture.stream)
            #expect(status.status.rawValue == "enabled")
            try await app.ssf.requestVerification(of: fixture.stream)
            #expect(client.requests.map(\.method) == [.GET, .GET, .POST])
        }
    }

    @Test("Signed poll delivery fetches public keys without credentials and acknowledges only valid events")
    func signedPoll() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let client = FakeIdPClient(on: app.eventLoopGroup.next())
            app.clients.use { _ in client }
            let issuer = try #require(URL(string: fixture.stream.transmitterURL))
            let endpoint = try #require(URL(string: "https://api.example.com/poll"))
            let signingKey = P256.Signing.PrivateKey()
            let publicKey = signingKey.publicKey.rawRepresentation
            let event = try JWTProcessor().createSecurityEventToken(
                issuer: issuer, audience: ["strato"], events: [sessionRevokedType: [:]],
                subject: .email(fixture.user.email), privateKey: signingKey)
            client.stub(
                urlContaining: "/.well-known/ssf-configuration",
                json: #"{"issuer":"https://idp.example.com","jwks_uri":"https://keys.example.com/jwks"}"#)
            client.stub(
                urlContaining: "/jwks",
                json: """
                    {"keys":[{"kty":"EC","crv":"P-256","alg":"ES256",
                    "x":"\(base64url(publicKey.prefix(32)))","y":"\(base64url(publicKey.suffix(32)))"}]}
                    """)
            client.stub(
                urlContaining: "/poll",
                json: """
                    {"sets":{"\(event.payload.jti)":"\(event.rawToken)","invalid":"malformed"}}
                    """)
            let receiver = GuardedSSFReceiver(
                app: app,
                configuration: SSFReceiverConfiguration(
                    transmitterURL: issuer, authToken: "management", expectedAudience: ["strato"]))
            let handler = SSFSignalProcessor(
                app: app, streamID: try fixture.stream.requireID(), organizationID: try fixture.organization.requireID()
            )
            let result = try await receiver.pollEvents(endpoint: endpoint, handler: handler)
            #expect(result.processed == 1)
            #expect(result.failed == 1)
            let jwks = try #require(client.requests(urlContaining: "/jwks").first)
            #expect(jwks.headers.bearerAuthorization == nil)
            let polls = client.requests(urlContaining: "/poll")
            #expect(polls.count == 2)
            let ack = try #require(polls.last)
            #expect(ack.headers.bearerAuthorization?.token == "management")
            let body = try #require(ack.body)
            let request = try JSONDecoder().decode(PollRequest.self, from: Data(buffer: body))
            #expect(request.ack == [event.payload.jti])
            #expect(request.setErrs?["invalid"] != nil)
        }
    }

    @Test("Valid session-revoked SET revokes the user's sessions")
    func sessionRevokedBumpsEpoch() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let set = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [sessionRevokedType: [:]],
                subID: ["format": "email", "email": "ssf@example.com"]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .accepted)

            let user = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(user.sessionEpoch == 1)
            #expect(user.disabledAt == nil)

            let audited = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "ssf.sessions_revoked").count()
            #expect(audited == 1)

            let stream = try #require(try await SSFStream.find(fixture.stream.id, on: app.db))
            #expect(stream.lastEventAt != nil)
        }
    }

    @Test("Credential compromise revokes sessions and deactivates API keys")
    func credentialCompromiseDeactivatesKeys() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let set = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [credentialCompromiseType: ["credential_type": "password"]],
                subID: ["format": "email", "email": "ssf@example.com"]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .accepted)

            let user = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(user.sessionEpoch == 1)

            let activeKeys = try await APIKey.query(on: app.db)
                .filter(\.$user.$id == fixture.user.id!)
                .filter(\.$isActive == true)
                .count()
            #expect(activeKeys == 0)
        }
    }

    @Test("Account disabled and enabled toggle the user's disabled state")
    func accountDisableEnableCycle() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)

            let disable = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [accountDisabledType: ["reason": "hijacking"]],
                subID: ["format": "email", "email": "ssf@example.com"]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: disable,
                expect: .accepted)
            var user = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(user.disabledAt != nil)
            #expect(user.sessionEpoch == 1)

            let enable = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [accountEnabledType: [:]],
                subID: ["format": "email", "email": "ssf@example.com"]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: enable,
                expect: .accepted)
            user = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(user.disabledAt == nil)
        }
    }

    @Test("Subjects outside the stream's organization are not acted on")
    func subjectOutsideOrgIgnored() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let outsider = try await TestDataBuilder(db: app.db)
                .createUser(username: "outsider", email: "outsider@example.com")

            let set = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [sessionRevokedType: [:]],
                subID: ["format": "email", "email": "outsider@example.com"]
            )
            // Still 202: the SET was valid; there was just nothing to do.
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .accepted)

            let user = try #require(try await User.find(outsider.id, on: app.db))
            #expect(user.sessionEpoch == 0)

            let unmatched = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "ssf.subject_unmatched").count()
            #expect(unmatched == 1)
        }
    }

    @Test("iss_sub subjects resolve scoped to the issuer's provider and organization")
    func issSubScopedToIssuer() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let builder = TestDataBuilder(db: app.db)

            // Same OIDC `sub` at two different issuers; only the provider for
            // the stream's transmitter (and organization) may match.
            let provider = OIDCProvider(
                organizationID: fixture.organization.id!,
                name: "IdP",
                clientID: "client",
                clientSecret: "secret",
                discoveryURL: "https://idp.example.com/.well-known/openid-configuration"
            )
            try await provider.save(on: app.db)

            let otherOrg = try await builder.createOrganization(name: "Other Org")
            let otherProvider = OIDCProvider(
                organizationID: otherOrg.id!,
                name: "Other IdP",
                clientID: "client",
                clientSecret: "secret",
                discoveryURL: "https://other-idp.example.com/.well-known/openid-configuration"
            )
            try await otherProvider.save(on: app.db)

            fixture.user.source = .oidc
            fixture.user.scimOrganizationID = nil
            fixture.user.scimProvisioned = false
            fixture.user.linkToOIDCProvider(provider.id!, subject: "shared-sub")
            try await fixture.user.save(on: app.db)
            let otherUser = try await builder.createUser(username: "other", email: "other@example.com")
            try await builder.addUserToOrganization(user: otherUser, organization: otherOrg)
            otherUser.linkToOIDCProvider(otherProvider.id!, subject: "shared-sub")
            try await otherUser.save(on: app.db)

            let set = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [sessionRevokedType: [:]],
                subID: ["format": "iss_sub", "iss": "https://idp.example.com", "sub": "shared-sub"]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .accepted)

            let target = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(target.sessionEpoch == 1)
            let bystander = try #require(try await User.find(otherUser.id, on: app.db))
            #expect(bystander.sessionEpoch == 0)

            // A foreign issuer with the same sub matches no provider in this
            // stream's organization: nothing happens.
            let foreign = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [sessionRevokedType: [:]],
                subID: [
                    "format": "iss_sub", "iss": "https://other-idp.example.com", "sub": "shared-sub",
                ]
            )
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: foreign,
                expect: .accepted)
            let unchanged = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(unchanged.sessionEpoch == 1)
        }
    }

    @Test("Push delivery requires the stream's bearer token")
    func rejectsBadBearerToken() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let set = try makeUnsignedSET(
                iss: "https://idp.example.com", events: [sessionRevokedType: [:]])

            try await self.deliver(
                app, streamID: fixture.stream.id!, token: nil, body: set, expect: .unauthorized)
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: "ssf_wrong", body: set,
                expect: .unauthorized)

            let user = try #require(try await User.find(fixture.user.id, on: app.db))
            #expect(user.sessionEpoch == 0)
        }
    }

    @Test("Push delivery enforces the SET content type and issuer")
    func rejectsBadContentTypeAndIssuer() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let set = try makeUnsignedSET(
                iss: "https://idp.example.com", events: [sessionRevokedType: [:]])

            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                contentType: .json, expect: .badRequest)

            let wrongIssuer = try makeUnsignedSET(
                iss: "https://evil.example.com", events: [sessionRevokedType: [:]])
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: wrongIssuer,
                expect: .badRequest)

            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: "not-a-jwt",
                expect: .badRequest)
        }
    }

    @Test("Unknown, disabled, and unregistered streams reject push delivery")
    func rejectsUnknownAndDisabledStreams() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            let set = try makeUnsignedSET(
                iss: "https://idp.example.com", events: [sessionRevokedType: [:]])

            try await self.deliver(
                app, streamID: UUID(), token: fixture.pushToken, body: set, expect: .notFound)

            // Unregistered (e.g. a failed re-register): the old token must
            // stop working even if it were still stored.
            fixture.stream.remoteStreamID = nil
            try await fixture.stream.save(on: app.db)
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .notFound)

            fixture.stream.remoteStreamID = "remote-stream-1"
            fixture.stream.enabled = false
            try await fixture.stream.save(on: app.db)
            try await self.deliver(
                app, streamID: fixture.stream.id!, token: fixture.pushToken, body: set,
                expect: .notFound)
        }
    }

    @Test("A transmitter that can't be reached or answers nonsense is a 502, not a 500")
    func transmitterFailures() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app,
                validator: { url in
                    #expect(url.host() == "accounts.google.com")
                    throw URLError(.cannotConnectToHost)
                })
            fixture.stream.transmitterURL = "https://accounts.google.com"
            // Registering for push would need a public address of this server first.
            fixture.stream.deliveryMethod = SSFDeliveryMethod.poll.rawValue
            try await fixture.stream.save(on: app.db)
            let base = "/api/organizations/\(fixture.organization.id!)/ssf-streams/\(fixture.stream.id!)"
            for (method, action) in [(HTTPMethod.GET, "status"), (.POST, "verify"), (.POST, "register")] {
                try await app.test(method, "\(base)/\(action)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.apiToken)
                } afterResponse: { res in
                    #expect(res.status == .badGateway, "\(action): \(res.body.string)")
                    #expect(res.body.string.contains("transmitter"))
                }
            }
        }
    }

    @Test("Poll endpoints outside the allow-list are never polled")
    func pollEndpointOutsideAllowListRejected() async throws {
        try await withSSFApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "polluser", email: "poll@example.com")
            let org = try await builder.createOrganization(name: "Poll Org")
            try await builder.addUserToOrganization(user: user, organization: org)

            // A stored endpoint pointing at a metadata service — as a
            // malicious transmitter could have returned before validation
            // existed — must be rejected at poll time.
            let stream = SSFStream(
                organizationID: org.id!,
                name: "poll",
                transmitterURL: "https://idp.example.com",
                deliveryMethod: .poll,
                createdByID: user.id!
            )
            stream.remoteStreamID = "remote-poll-1"
            stream.pollEndpoint = "https://169.254.169.254/poll"
            try await stream.save(on: app.db)

            do {
                _ = try await app.ssf.pollStream(stream, on: app.db)
                Issue.record("Expected poll endpoint validation to throw")
            } catch let abort as Abort {
                #expect(abort.status == .unprocessableEntity)
            }
        }
    }
}

// MARK: - Stream management API

@Suite("SSF Stream API Tests", .serialized, .postgresFixture)
final class SSFStreamAPITests {
    @Test("Stream CRUD via the organization-scoped API")
    func streamCRUD() async throws {
        try await withSSFApp(allowUnverifiedTokens: false) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "ssfadmin", email: "admin@example.com")
            let org = try await builder.createOrganization(name: "CRUD Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            let token = try await user.generateAPIKey(on: app.db)
            let base = "/api/organizations/\(org.id!.uuidString)/ssf-streams"

            var streamID: UUID?
            try await app.test(.POST, base) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSSFStreamRequest(
                        name: "Okta",
                        description: "Workforce IdP",
                        transmitterURL: "https://idp.example.com",
                        authToken: "management-secret",
                        expectedIssuer: nil,
                        expectedAudience: ["https://strato.example.com"],
                        deliveryMethod: .push,
                        eventsRequested: [sessionRevokedType]
                    ))
            } afterResponse: { res in
                #expect(res.status == .created)
                let body = try res.content.decode(SSFStreamResponse.self)
                streamID = body.id
                #expect(body.name == "Okta")
                #expect(body.deliveryMethod == "push")
                #expect(body.registered == false)
                #expect(body.eventsRequested == [sessionRevokedType])
                // The management auth token must never round-trip.
                #expect(!res.body.string.contains("management-secret"))
            }
            let id = try #require(streamID)

            try await app.test(.GET, base) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode([SSFStreamResponse].self)
                #expect(body.count == 1)
            }

            try await app.test(.PUT, "\(base)/\(id.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSSFStreamRequest(
                        name: "Okta prod",
                        description: nil,
                        authToken: nil,
                        expectedIssuer: nil,
                        expectedAudience: nil,
                        eventsRequested: nil,
                        enabled: false
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(SSFStreamResponse.self)
                #expect(body.name == "Okta prod")
                #expect(body.enabled == false)
            }

            try await app.test(.DELETE, "\(base)/\(id.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let remaining = try await SSFStream.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Management auth tokens are stored encrypted at rest and re-encrypted on update")
    func authTokenEncryptedAtRest() async throws {
        try await withSSFApp(allowUnverifiedTokens: false) { app in
            let key = try SecretsEncryptionService.parseKey(String(repeating: "ef", count: 32))
            app.secretsEncryption = SecretsEncryptionService(key: key)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "ssfenc", email: "enc@example.com")
            let org = try await builder.createOrganization(name: "Enc Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            let token = try await user.generateAPIKey(on: app.db)
            let base = "/api/organizations/\(org.id!.uuidString)/ssf-streams"

            var streamID: UUID?
            try await app.test(.POST, base) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSSFStreamRequest(
                        name: "Okta",
                        description: nil,
                        transmitterURL: "https://idp.example.com",
                        authToken: "management-secret-original",
                        expectedIssuer: nil,
                        expectedAudience: nil,
                        deliveryMethod: .poll,
                        eventsRequested: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .created)
                streamID = try res.content.decode(SSFStreamResponse.self).id
            }
            let id = try #require(streamID)

            let created = try await SSFStream.find(id, on: app.db)
            let storedToken = try #require(created?.authToken)
            #expect(storedToken.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            #expect(!storedToken.contains("management-secret-original"))
            let decrypted = try app.secretsEncryption.decrypt(storedToken)
            #expect(decrypted == "management-secret-original")

            // Rotating the token through the update path re-encrypts it.
            try await app.test(.PUT, "\(base)/\(id.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSSFStreamRequest(
                        name: nil,
                        description: nil,
                        authToken: "rotated-token",
                        expectedIssuer: nil,
                        expectedAudience: nil,
                        eventsRequested: nil,
                        enabled: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let updated = try await SSFStream.find(id, on: app.db)
            let rotatedStored = try #require(updated?.authToken)
            #expect(rotatedStored.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            let rotatedDecrypted = try app.secretsEncryption.decrypt(rotatedStored)
            #expect(rotatedDecrypted == "rotated-token")
        }
    }

    @Test("Receiver construction decrypts the stored management auth token")
    func receiverDecryptsStoredAuthToken() async throws {
        try await withSSFApp(allowUnverifiedTokens: false) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "ssfrecv", email: "recv@example.com")
            let org = try await builder.createOrganization(name: "Recv Org")

            let key = try SecretsEncryptionService.parseKey(String(repeating: "ab", count: 32))
            app.secretsEncryption = SecretsEncryptionService(key: key)

            let stream = SSFStream(
                organizationID: org.id!,
                name: "Encrypted",
                transmitterURL: "https://idp.example.com",
                authToken: try app.secretsEncryption.encrypt("management-secret"),
                deliveryMethod: .poll,
                createdByID: user.id!
            )
            try await stream.save(on: app.db)

            // With the key configured, building the receiver decrypts the token.
            _ = try await app.ssf.receiver(for: stream)

            // Without it, the encrypted token must fail loudly instead of being
            // sent to the transmitter as-is.
            let streamID = try stream.requireID()
            await app.ssf.invalidateReceiver(for: streamID)
            app.secretsEncryption = .disabled
            await #expect(throws: (any Error).self) {
                _ = try await app.ssf.receiver(for: stream)
            }
        }
    }

    @Test("Stream creation validates the transmitter URL")
    func createRejectsInvalidTransmitterURL() async throws {
        try await withSSFApp(allowUnverifiedTokens: false) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "ssfadmin2", email: "a2@example.com")
            let org = try await builder.createOrganization(name: "URL Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            let token = try await user.generateAPIKey(on: app.db)

            // Malformed, plaintext, and non-allow-listed transmitter hosts are
            // all rejected: streams drive server-side HTTP requests (SSRF).
            for badURL in ["not a url", "http://idp.example.com", "https://169.254.169.254"] {
                try await app.test(.POST, "/api/organizations/\(org.id!.uuidString)/ssf-streams") {
                    req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateSSFStreamRequest(
                            name: "bad",
                            description: nil,
                            transmitterURL: badURL,
                            authToken: nil,
                            expectedIssuer: nil,
                            expectedAudience: nil,
                            deliveryMethod: .poll,
                            eventsRequested: nil
                        ))
                } afterResponse: { res in
                    #expect(res.status == .unprocessableEntity, "expected 422 for \(badURL)")
                }
            }
        }
    }

    @Test("Stream mutations require organization admin")
    func mutationsRequireAdmin() async throws {
        try await withSSFApp(allowUnverifiedTokens: false) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "member", email: "m@example.com")
            let org = try await builder.createOrganization(name: "Denied Org")
            try await builder.addUserToOrganization(user: user, organization: org)
            let token = try await user.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/organizations/\(org.id!.uuidString)/ssf-streams") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSSFStreamRequest(
                        name: "nope",
                        description: nil,
                        transmitterURL: "https://idp.example.com",
                        authToken: nil,
                        expectedIssuer: nil,
                        expectedAudience: nil,
                        deliveryMethod: .push,
                        eventsRequested: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }
}

// MARK: - UserSecurityMiddleware

@Suite("User Security Middleware Tests", .serialized, .postgresFixture)
final class UserSecurityMiddlewareTests {
    private struct OKResponder: AsyncResponder {
        func respond(to request: Request) async throws -> Response {
            Response(status: .ok)
        }
    }

    /// Run `UserSecurityMiddleware` on a fresh request, wrapped in Vapor's
    /// sessions middleware (accessing `req.session` without it is a fatal
    /// error). `setup` runs inside the session context, standing in for the
    /// authenticators and login handlers.
    private func respond(
        _ app: Application,
        setup: @escaping @Sendable (Request) async throws -> Void
    ) async throws -> Response {
        let req = Request(
            application: app, method: .GET, url: URI(path: "/api/vms"),
            on: app.eventLoopGroup.next())
        let inner = BasicResponder { request in
            let promise = request.eventLoop.makePromise(of: Response.self)
            promise.completeWithTask {
                try await setup(request)
                return try await UserSecurityMiddleware().respond(to: request, chainingTo: OKResponder())
            }
            return promise.futureResult
        }
        return try await app.sessions.middleware.respond(to: req, chainingTo: inner).get()
    }

    @Test("Requests pass when the session epoch matches")
    func matchingEpochPasses() async throws {
        try await withTestApp { app in
            let user = try await TestDataBuilder(db: app.db)
                .createUser(username: "epoch0", email: "e0@example.com")
            let res = try await self.respond(app) { req in
                try await req.beginSession(for: user)
                req.session.authenticate(user)
            }
            #expect(res.status == .ok)
        }
    }

    @Test("A bumped session epoch revokes existing sessions")
    func bumpedEpochRevokesSession() async throws {
        try await withTestApp { app in
            let user = try await TestDataBuilder(db: app.db)
                .createUser(username: "epoch1", email: "e1@example.com")
            let res = try await self.respond(app) { req in
                try await req.beginSession(for: user)
                req.session.authenticate(user)
                // The signal handler bumps the epoch after login.
                user.sessionEpoch += 1
                try await user.save(on: app.db)
            }
            #expect(res.status == .unauthorized)
        }
    }

    @Test("Sessions with no epoch stamp count as epoch zero")
    func missingStampCountsAsZero() async throws {
        try await withTestApp { app in
            let user = try await TestDataBuilder(db: app.db)
                .createUser(username: "legacy", email: "legacy@example.com")

            // No stamp: a pre-feature session. Epoch 0 still matches.
            let ok = try await self.respond(app) { req in
                req.auth.login(user)
                req.session.authenticate(user)
            }
            #expect(ok.status == .ok)

            user.sessionEpoch = 1
            try await user.save(on: app.db)
            let revoked = try await self.respond(app) { req in
                req.auth.login(user)
                req.session.authenticate(user)
            }
            #expect(revoked.status == .unauthorized)
        }
    }

    @Test("Disabled accounts are rejected on any authenticated request")
    func disabledAccountRejected() async throws {
        try await withTestApp { app in
            let user = try await TestDataBuilder(db: app.db)
                .createUser(username: "disabled", email: "d@example.com")
            user.disabledAt = Date()
            try await user.save(on: app.db)

            // No session at all — the API-key path is rejected too.
            let res = try await self.respond(app) { req in
                req.auth.login(user)
            }
            #expect(res.status == .forbidden)
        }
    }

    @Test("API-key requests survive an epoch mismatch without reviving the revoked session")
    func apiKeyRequestsLeaveStaleSessionsRevoked() async throws {
        try await withTestApp { app in
            let user = try await TestDataBuilder(db: app.db)
                .createUser(username: "keyed", email: "k@example.com")
            let res = try await self.respond(app) { req in
                try await req.beginSession(for: user)
                req.session.authenticate(user)
                user.sessionEpoch = 3
                try await user.save(on: app.db)
                req.apiKey = APIKey()  // marks the request bearer-authenticated
            }
            #expect(res.status == .ok)

            // A fresh stamp would let the revoked cookie sign in again.
            let cookie = try #require(res.headers.setCookie?["vapor-session"]?.string)
            let session = try #require(try await app.peekSession(SessionID(string: cookie)))
            #expect(session[UserSecurityMiddleware.sessionEpochKey] == "0")
        }
    }

    @Test("End to end: a delivered session-revoked SET locks out the session")
    func endToEndSessionRevocation() async throws {
        try await withSSFApp { app in
            let fixture = try await makePushFixture(app)

            // A logged-in browser session established before the signal passes.
            let user = fixture.user
            let ok = try await self.respond(app) { req in
                try await req.beginSession(for: user)
                req.session.authenticate(user)
            }
            #expect(ok.status == .ok)

            let set = try makeUnsignedSET(
                iss: "https://idp.example.com",
                events: [sessionRevokedType: [:]],
                subID: ["format": "email", "email": "ssf@example.com"]
            )
            try await app.test(.POST, "/ssf/events/\(fixture.stream.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.pushToken)
                req.headers.contentType = secEventMediaType
                req.body = ByteBufferAllocator().buffer(string: set)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            // The same session (epoch stamp 0) is now revoked.
            let refreshed = try #require(try await User.find(fixture.user.id, on: app.db))
            let denied = try await self.respond(app) { req in
                req.auth.login(refreshed)
                req.session.authenticate(refreshed)
                req.session.data[UserSecurityMiddleware.sessionEpochKey] = "0"
            }
            #expect(denied.status == .unauthorized)
        }
    }
}

// MARK: - Transmitter URL allow-list

/// Exercise the SSF host allow-list separately from address pinning.
@Suite("SSF Transmitter URL Validation", .postgresFixture)
struct SSFTransmitterURLValidationTests {
    private func validate(_ url: String, suffixes: [String], hosts: Set<String> = []) throws {
        try SSFValidation.validateTransmitterURL(
            url, label: "transmitterURL", allowedHosts: hosts, allowedSuffixes: suffixes)
    }

    /// The trap: `SSF_TRANSMITTER_ALLOWED_SUFFIXES` defaults to the OIDC suffix
    /// list, so an operator who writes `example.com` there (or in
    /// `OIDC_DISCOVERY_ALLOWED_SUFFIXES`, which feeds this) must not thereby
    /// allow `evilexample.com` to receive stream-management calls.
    @Test("A dotless suffix entry does not match a lookalike domain")
    func dotlessSuffixMatchesOnLabelBoundary() throws {
        try validate("https://events.example.com/ssf", suffixes: ["example.com"])
        try validate("https://example.com/ssf", suffixes: ["example.com"])

        #expect(throws: (any Error).self) {
            try self.validate("https://evilexample.com/ssf", suffixes: ["example.com"])
        }
    }

    @Test("A leading-dot entry still matches subdomains only")
    func leadingDotSuffixMatchesSubdomains() throws {
        try validate("https://events.example.com/ssf", suffixes: [".example.com"])

        #expect(throws: (any Error).self) {
            try self.validate("https://evilexample.com/ssf", suffixes: [".example.com"])
        }
    }

    @Test("Plaintext and unlisted hosts are refused")
    func rejectsPlaintextAndUnlistedHosts() throws {
        #expect(throws: (any Error).self) {
            try self.validate("http://events.example.com/ssf", suffixes: ["example.com"])
        }
        #expect(throws: (any Error).self) {
            try self.validate("https://169.254.169.254/ssf", suffixes: ["example.com"])
        }
    }
}
