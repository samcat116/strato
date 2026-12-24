import AsyncHTTPClient
import Crypto
import Fluent
import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import X509

import AppTestSupport
@testable import App

/// The signer that asks OpenBao (ADR 0018).
///
/// The first half runs against the real server with the configuration that
/// Compose and Helm install, because the limits it tests live in that
/// configuration. It needs the `bao` program:
/// `STRATO_TEST_OPENBAO=/path/to/bao swift test --filter KeyServiceTests`.
@Suite("Key service", .serialized, .postgresFixture)
struct KeyServiceTests {
    private static let program = ProcessInfo.processInfo.environment["STRATO_TEST_OPENBAO"]
    private static let secret = "the control plane's secret"

    private static func request(_ key: P256.Signing.PrivateKey = .init()) throws -> CertificateSigningRequest {
        try CertificateSigningRequest(
            version: .v1, subject: DistinguishedName { CommonName("ignored") }, privateKey: .init(key),
            attributes: .init())
    }

    private func organization(on app: Application) async throws -> UUID {
        try await TestDataBuilder(db: app.db).createOrganization(name: "Keys \(UUID())").requireID()
    }

    private func order(
        _ organizationID: UUID, _ trustDomain: String, _ request: CertificateSigningRequest,
        lifetime: TimeInterval = 900
    ) -> GuestCertificateOrder {
        GuestCertificateOrder(
            organizationID: organizationID,
            identity: SPIFFEIdentity(trustDomain: trustDomain, path: "/vm/\(UUID().uuidString.lowercased())"),
            signingRequest: request, lifetime: lifetime)
    }

    @Test("A leaf chains to its organization's root and to no other", .enabled(if: program != nil))
    func realSigning() async throws {
        try await withTestApp { app in
            try await withOpenBao { address in
                let authority = authority(at: address, on: app)
                let one = try await organization(on: app), two = try await organization(on: app)
                let domain = try await authority.prepare(organizationID: one, on: app.db).trustDomain
                let otherDomain = try await authority.prepare(organizationID: two, on: app.db).trustDomain
                #expect(domain != otherDomain)

                let key = P256.Signing.PrivateKey()
                let order = try order(one, domain, Self.request(key))
                let issued = try await authority.issue(order, on: app.db)
                let other = try await authority.issue(self.order(two, otherDomain, Self.request()), on: app.db)

                let leaf = try Certificate(derEncoded: Array(issued.chain[0]))
                #expect(leaf.publicKey == Certificate.PublicKey(key.publicKey))
                #expect(
                    try leaf.extensions.subjectAlternativeNames.map(Array.init)
                        == [.uniformResourceIdentifier(order.identity.uri)])
                #expect(try leaf.extensions.basicConstraints == .notCertificateAuthority)
                #expect(abs(issued.notAfter.timeIntervalSinceNow - 900) < 60)
                #expect(try Self.verifies(leaf, against: issued.bundle))
                #expect(try !Self.verifies(leaf, against: other.bundle))
            }
        }
    }

    @Test("Preparing twice, even at once, keeps one signer", .enabled(if: program != nil))
    func realPrepareIsIdempotent() async throws {
        try await withTestApp { app in
            try await withOpenBao { address in
                // Several organizations, because what goes wrong here is a race.
                for _ in 0..<8 {
                    let organizationID = try await organization(on: app)
                    let signers = try await withThrowingTaskGroup(of: GuestSigner.self) { group in
                        // Separate clients, as separate replicas would be.
                        for _ in 0..<6 {
                            let authority = authority(at: address, on: app)
                            group.addTask { try await authority.prepare(organizationID: organizationID, on: app.db) }
                        }
                        return try await group.reduce(into: [GuestSigner]()) { $0.append($1) }
                    }
                    #expect(Set(signers.map(\.trustDomain)).count == 1)
                    #expect(signers.compactMap(\.change) == [.created])
                }
                let sequences = try await OrgTrustDomain.query(on: app.db).all().map(\.bundleSequence)
                #expect(sequences == Array(repeating: 1, count: 8))
            }
        }
    }

    @Test("The installed rules hold against a control plane that breaks them", .enabled(if: program != nil))
    func realLimits() async throws {
        try await withTestApp { app in
            try await withOpenBao { address in
                let authority = authority(at: address, on: app)
                let organizationID = try await organization(on: app)
                let domain = try await authority.prepare(organizationID: organizationID, on: app.db).trustDomain
                let issuer = KeyServiceCertificateAuthority.issuerName(forOrganization: organizationID)
                let pem = try Self.request().serializeAsPEM().pemString

                await #expect(throws: KeyServiceClient.Failure.self) {
                    _ = try await authority.keyService.sign(
                        issuer: issuer, request: pem, spiffeID: "spiffe://strato.local/control-plane", lifetime: 900)
                }
                let year = try await authority.issue(
                    order(organizationID, domain, Self.request(), lifetime: 365 * 86_400), on: app.db)
                #expect(year.notAfter.timeIntervalSinceNow <= 86_400)
            }
        }
    }

    @Test("A key service that lost its data gets a new root and a higher bundle sequence", .enabled(if: program != nil))
    func realLoss() async throws {
        try await withTestApp { app in
            let organizationID = try await organization(on: app)
            var bundles: [Data] = []
            for sequence in 1...2 {
                try await withOpenBao { address in
                    let authority = authority(at: address, on: app)
                    if sequence == 2 {
                        // Until someone turns certificates on again, only this
                        // organization fails, and the metric says so.
                        let trustDomain = OrgTrustDomain.trustDomain(
                            forOrganization: organizationID, platformTrustDomain: "strato.local")
                        let lost = await #expect(throws: KeyServiceClient.Failure.self) {
                            _ = try await authority.issue(
                                order(organizationID, trustDomain, Self.request()), on: app.db)
                        }
                        let failure = try #require(lost)
                        #expect(GuestSignerResult(failure) == .failed)
                    }
                    let signer = try await authority.prepare(organizationID: organizationID, on: app.db)
                    #expect(signer.change == (sequence == 1 ? .created : .replaced))
                    #expect(try await authority.prepare(organizationID: organizationID, on: app.db).change == nil)
                    let issued = try await authority.issue(
                        order(organizationID, signer.trustDomain, Self.request()), on: app.db)
                    #expect(issued.bundleSequence == Int64(sequence))
                    bundles += issued.bundle
                }
            }
            #expect(Set(bundles).count == 2)
        }
    }

    // MARK: - Without the server

    @Test("The metric tells a signer's failure from the key service's")
    func classifiesFailures() async throws {
        #expect(GuestSignerResult(GuestCertificateAuthorityError.noSigner) == .noSigner)
        #expect(GuestSignerResult(GuestCertificateAuthorityError.notConfigured) == .noSigner)
        #expect(GuestSignerResult(KeyServiceClient.Failure.status(400, [])) == .refused)
        #expect(GuestSignerResult(KeyServiceClient.Failure.status(503, ["sealed"])) == .failed)
        #expect(GuestSignerResult(CancellationError()) == .internalError)
        try await withTestApp { app in
            let error = await #expect(throws: (any Error).self) {
                _ = try await authority(at: "http://127.0.0.1:1", on: app)
                    .prepare(organizationID: UUID(), on: app.db)
            }
            let thrown = try #require(error)
            #expect(GuestSignerResult(thrown) == .unreachable)
        }
    }

    @Test("Nothing is signed for a deleted organization or in another one's domain")
    func refusesWithoutAsking() async throws {
        try await withTestApp { app in
            // Nothing listens here: a refusal that asked would fail differently.
            let authority = authority(at: "http://127.0.0.1:1", on: app)
            let organizationID = try await organization(on: app)
            let domain = OrgTrustDomain()
            domain.organizationID = organizationID
            domain.trustDomain = "org-1.strato.local"
            domain.phase = .active
            domain.bundlePEM = "unused"
            domain.bundleSequence = 1
            try await domain.save(on: app.db)

            await #expect(throws: GuestCertificateAuthorityError.trustDomainMismatch) {
                _ = try await authority.issue(
                    order(organizationID, "org-2.strato.local", Self.request()), on: app.db)
            }
            try await OrgTrustDomain.retire(organizationID: organizationID, on: app.db)
            await #expect(throws: GuestCertificateAuthorityError.noSigner) {
                _ = try await authority.issue(
                    order(organizationID, "org-1.strato.local", Self.request()), on: app.db)
            }
        }
    }

    @Test(
        "A key service that refuses or is down is not asked to create a signer",
        arguments: [400, 403, 429, 502, 503, 504])
    func outageCreatesNothing(status: Int) async throws {
        var environment = Environment.testing
        environment.arguments = ["vapor"]
        let server = try await Application.make(environment)
        let created = NIOLockedValueBox(0)
        server.post("v1", "auth", "approle", "login") { _ in
            #"{"auth":{"client_token":"t","lease_duration":900}}"#
        }
        server.get("v1", "guest-pki", "issuer", ":name", "json") { _ in
            Response(status: .init(statusCode: status))
        }
        server.post("v1", "guest-pki", "issuers", "generate", "root", "internal") { _ in
            created.withLockedValue { $0 += 1 }
            return #"{"data":{"certificate":"another root"}}"#
        }
        do {
            try await server.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(server.http.server.shared.localAddress?.port)
            let client = KeyServiceClient(
                configuration: .init(
                    address: URL(string: "http://127.0.0.1:\(port)")!, secret: Self.secret, trustRoots: nil),
                http: HTTPClient.shared)
            await #expect(throws: KeyServiceClient.Failure.self) {
                _ = try await client.issuer(named: "org-1", trustDomain: "org-1.strato.local", lifetime: 3600)
            }
            #expect(created.withLockedValue { $0 } == 0)
        } catch {
            Issue.record(error)
        }
        await server.server.shutdown()
        try await server.asyncShutdown()
    }

    @Test("The address must be encrypted unless it stays on this host, and needs a secret")
    func configuration() async throws {
        func load(_ values: [String: String]) async throws -> KeyServiceClient.Configuration? {
            try KeyServiceClient.Configuration.fromConfiguration(
                try await ControlPlaneConfiguration.load(environmentVariables: values, for: .testing))
        }
        #expect(try await load([:]) == nil)
        #expect(try await load(["KEY_SERVICE_ADDRESS": ""]) == nil)
        for address in ["http://127.0.0.1:8200", "https://keys.example.com:8200"] {
            #expect(
                try await load(["KEY_SERVICE_ADDRESS": address, "KEY_SERVICE_SECRET": "s"])?.address.absoluteString
                    == address)
        }
        await #expect(throws: KeyServiceConfigurationError.self) {
            _ = try await load(["KEY_SERVICE_ADDRESS": "http://keys.example.com:8200", "KEY_SERVICE_SECRET": "s"])
        }
        await #expect(throws: KeyServiceConfigurationError.self) {
            _ = try await load(["KEY_SERVICE_ADDRESS": "https://keys.example.com:8200"])
        }
    }

    // MARK: - Support

    private func authority(at address: String, on app: Application) -> KeyServiceCertificateAuthority {
        KeyServiceCertificateAuthority(
            platformTrustDomain: "strato.local",
            keyService: KeyServiceClient(
                configuration: .init(address: URL(string: address)!, secret: Self.secret, trustRoots: nil),
                http: app.http.client.shared))
    }

    private static func verifies(_ leaf: Certificate, against bundle: [Data]) throws -> Bool {
        try bundle.map { try Certificate(derEncoded: Array($0)) }.contains { root in
            leaf.issuer == root.subject && root.publicKey.isValidSignature(leaf.signature, for: leaf)
        }
    }

    /// Run OpenBao on an empty directory with the shipped `strato.hcl`.
    private func withOpenBao(_ test: (String) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("key-service-\(UUID())")
        let data = directory.appendingPathComponent("data")
        let configuration = directory.appendingPathComponent("config")
        for path in [data, configuration] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        let shipped = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../deploy/compose/key-service").standardizedFileURL
        let port = Int.random(in: 20_000..<30_000)
        try FileManager.default.copyItem(
            at: shipped.appendingPathComponent("strato.hcl"), to: configuration.appendingPathComponent("strato.hcl"))
        try String(contentsOf: shipped.appendingPathComponent("server.hcl"), encoding: .utf8)
            .replacingOccurrences(of: "/openbao/file", with: data.path)
            .replacingOccurrences(of: ":8200", with: ":\(port)")
            .replacingOccurrences(of: ":8201", with: ":\(port + 10_000)")
            .write(to: configuration.appendingPathComponent("server.hcl"), atomically: true, encoding: .utf8)

        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.program))
        server.arguments = ["server", "-config=\(configuration.path)"]
        server.environment = [
            "KEY_SERVICE_UNSEAL_KEY": String(repeating: "ab", count: 32),
            "KEY_SERVICE_SECRET": Self.secret,
            "KEY_SERVICE_OPERATOR_PASSWORD": "operator",
        ]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer {
            server.terminate()
            server.waitUntilExit()
        }

        let address = "http://127.0.0.1:\(port)"
        let probe = KeyServiceClient(
            configuration: .init(address: URL(string: address)!, secret: Self.secret, trustRoots: nil),
            http: HTTPClient.shared)
        // Ready once the control plane can sign in, which is the last thing the
        // server sets up for it.
        for attempt in 1... {
            do {
                _ = try await probe.issuer(named: "probe", trustDomain: "org-probe.strato.local", lifetime: 3600)
                break
            } catch  where attempt < 60 {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        try await test(address)
    }
}
