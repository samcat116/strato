import Crypto
import Fluent
import Foundation
import NIOConcurrencyHelpers
import SPIREServerAPI
import StratoShared
import Vapor

@testable import App

/// A SPIRE server that says yes. Both replicas talk to one.
actor DoubleFireSPIREServer: SPIREServerAPI {
    private var tokens = 0

    func createJoinToken(ttlSeconds: Int32, agentID: String?) async throws -> SPIREJoinToken {
        tokens += 1
        return SPIREJoinToken(
            value: "join-token-\(tokens)", expiresAt: Date().addingTimeInterval(TimeInterval(ttlSeconds)))
    }

    func createEntry(
        spiffeID: String, parentID: String, selectors: [SPIRESelector], x509SVIDTTLSeconds: Int32
    ) async throws -> SPIREEntryCreationResult { .created(entryID: "entry") }

    func deleteEntries(spiffeID: String) async throws -> Int { 1 }
    func evictAgent(spiffeID: String) async throws -> Bool { true }

    func mintJWTSVID(spiffeID: String, audience: [String], ttlSeconds: Int32) async throws -> SPIREJWTSVID {
        SPIREJWTSVID(
            token: "jwt", spiffeID: spiffeID, expiresAt: Date().addingTimeInterval(TimeInterval(ttlSeconds)))
    }

    func listEntries() async throws -> [SPIREEntry] { [] }
    func listAgents() async throws -> [SPIREAgent] { [] }
    func listFederationRelationships() async throws -> [SPIREFederationRelationship] { [] }
    func getBundle() async throws -> SPIREBundle { SPIREBundle(trustDomain: "strato.local", x509Authorities: []) }

    static func install(_ server: DoubleFireSPIREServer, on app: Application) {
        app.spireRegistrationService = SPIRERegistrationService(
            api: server,
            config: SPIRERegistrationConfig(
                trustDomain: "strato.local", serverAPIAddress: .tcp(host: "127.0.0.1", port: 1),
                serverPublicAddress: "spire.example.com:8085",
                agentSelectors: [SPIRESelector(type: "unix", value: "uid:0")], svidTTLSeconds: 1800),
            logger: app.logger)
        app.spireService = SPIREService(
            config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
            logger: app.logger, httpClient: app.client)
    }
}

/// Signs nothing, but keeps the row that says which organization has a signer.
struct DoubleFireCertificateAuthority: GuestCertificateAuthority {
    func prepare(organizationID: UUID, on db: any Database) async throws -> GuestSigner {
        let name = OrgTrustDomain.trustDomain(forOrganization: organizationID, platformTrustDomain: "strato.local")
        if try await OrgTrustDomain.query(on: db).filter(\.$organizationID == organizationID).first() == nil {
            let domain = OrgTrustDomain()
            domain.organizationID = organizationID
            domain.trustDomain = name
            domain.phase = .active
            domain.bundleSequence = 1
            try await domain.save(on: db)
            return GuestSigner(trustDomain: name, bundleSequence: 1, change: .created)
        }
        return GuestSigner(trustDomain: name, bundleSequence: 1, change: nil)
    }

    func issue(_ order: GuestCertificateOrder, on db: any Database) async throws -> IssuedGuestCertificate {
        IssuedGuestCertificate(
            chain: [Data([0x30, 0])], bundle: [Data([0x30, 0])], bundleSequence: 1,
            notAfter: Date().addingTimeInterval(order.lifetime))
    }
}

/// Answers for the identity providers and event transmitters at `example.com`.
final class DoubleFireInternet: Client, Sendable {
    private static let answers: [(part: String, status: HTTPStatus, json: String)] = [
        (
            "ssf-configuration", .ok,
            """
            {"issuer":"https://idp.example.com","jwks_uri":"https://idp.example.com/k",
             "delivery_methods_supported":["urn:ietf:rfc:8935","urn:ietf:rfc:8936"],
             "configuration_endpoint":"https://idp.example.com/streams",
             "status_endpoint":"https://idp.example.com/status",
             "verification_endpoint":"https://idp.example.com/verify"}
            """
        ),
        (
            "/streams", .created,
            """
            {"stream_id":"remote","iss":"https://idp.example.com","aud":"strato","events_delivered":[],
             "delivery":{"method":"urn:ietf:rfc:8936","endpoint_url":"https://idp.example.com/events"}}
            """
        ),
        ("/verify", .noContent, ""),
        // The same event every time, as a transmitter does until it sees the receipt.
        (
            "/events", .ok,
            #"{"sets":{"event-1":"\#(DoubleFireWorldBuilder.securityEvent(about: "provisioned@example.com"))"}}"#
        ),
        ("hooks.example.com", .ok, ""),
        ("/k", .ok, #"{"keys":[]}"#),
    ]

    let eventLoop: any EventLoop
    /// Every request, so that a test can count them.
    private let sent: NIOLockedValueBox<[String]>

    init(on eventLoop: any EventLoop, sent: NIOLockedValueBox<[String]>) {
        self.eventLoop = eventLoop
        self.sent = sent
    }
    func delegating(to eventLoop: any EventLoop) -> any Client { DoubleFireInternet(on: eventLoop, sent: sent) }

    func send(_ request: ClientRequest) -> EventLoopFuture<ClientResponse> {
        sent.withLockedValue { $0.append("\(request.method) \(request.url.string)") }
        guard let answer = Self.answers.first(where: { request.url.string.contains($0.part) }) else {
            return eventLoop.makeFailedFuture(Abort(.badGateway, reason: "nothing at \(request.url.string)"))
        }
        return eventLoop.makeSucceededFuture(
            ClientResponse(
                status: answer.status, headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: answer.json)))
    }
}

/// A security key: it makes a passkey and signs with it, as a browser would relay.
struct DoubleFirePasskey {
    let key = P256.Signing.PrivateKey()
    let credentialID: [UInt8]
    let relyingParty: String
    let origin: String

    /// What the server stores.
    var publicKey: [UInt8] {
        let point = Array(key.publicKey.rawRepresentation)
        return [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20] + point.prefix(32) + [0x22, 0x58, 0x20]
            + point.suffix(32)
    }

    private func clientData(_ type: String, _ challenge: String) -> [UInt8] {
        Array(#"{"type":"\#(type)","challenge":"\#(challenge)","origin":"\#(origin)"}"#.utf8)
    }

    private func authenticatorData(flags: UInt8) -> [UInt8] {
        Array(SHA256.hash(data: Data(relyingParty.utf8))) + [flags, 0, 0, 0, 0]
    }

    /// The `response` of `navigator.credentials.create`.
    func registration(challenge: String) -> String {
        let data =
            authenticatorData(flags: 0x45) + [UInt8](repeating: 0, count: 16) + [0, UInt8(credentialID.count)]
            + credentialID + publicKey
        // {"fmt": "none", "attStmt": {}, "authData": …}
        let object: [UInt8] =
            [0xa3, 0x63] + Array("fmt".utf8) + [0x64] + Array("none".utf8) + [0x67] + Array("attStmt".utf8)
            + [0xa0, 0x68] + Array("authData".utf8) + [0x58, UInt8(data.count)] + data
        let id = Base64URL.encode(credentialID)
        return """
            {"id":"\(id)","rawId":"\(id)","type":"public-key","response":{
             "clientDataJSON":"\(Base64URL.encode(clientData("webauthn.create", challenge)))",
             "attestationObject":"\(Base64URL.encode(object))"}}
            """
    }

    /// The `response` of `navigator.credentials.get`.
    func assertion(challenge: String) throws -> String {
        let data = authenticatorData(flags: 0x05)
        let client = clientData("webauthn.get", challenge)
        let signature = try key.signature(for: Data(data + Array(SHA256.hash(data: Data(client)))))
        let id = Base64URL.encode(credentialID)
        return """
            {"id":"\(id)","rawId":"\(id)","type":"public-key","response":{
             "clientDataJSON":"\(Base64URL.encode(client))","authenticatorData":"\(Base64URL.encode(data))",
             "signature":"\(Base64URL.encode(Array(signature.derRepresentation)))"}}
            """
    }
}

/// Compiles each set of policies once for all the replicas of a test run.
/// Compiling takes most of the time an application needs to start.
final class DoubleFireCedarEngine: CedarEngine, @unchecked Sendable {
    static let shared = DoubleFireCedarEngine()

    private struct Key: Hashable {
        let schema: String
        let policies: [String]

        init(_ schema: String, _ policies: [CedarPolicySource]) {
            self.schema = schema
            self.policies = policies.flatMap { [$0.id, $0.text] }
        }
    }

    private let engine = SwiftCedarEngine()
    private let lock = NSLock()
    private var compiled: [Key: any CedarCompiledPolicySet] = [:]
    private var issues: [Key: String?] = [:]

    func compile(schemaText: String, policies: [CedarPolicySource]) throws -> any CedarCompiledPolicySet {
        let key = Key(schemaText, policies)
        if let known = lock.withLock({ compiled[key] }) { return known }
        let new = try engine.compile(schemaText: schemaText, policies: policies)
        lock.withLock { compiled[key] = new }
        return new
    }

    func policyIssue(schemaText: String, policy: CedarPolicySource) -> String? {
        let key = Key(schemaText, [policy])
        if let known = lock.withLock({ issues[key] }) { return known }
        let issue = engine.policyIssue(schemaText: schemaText, policy: policy)
        lock.withLock { issues[key] = .some(issue) }
        return issue
    }
}
