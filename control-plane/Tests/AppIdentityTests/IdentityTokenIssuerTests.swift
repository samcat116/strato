import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("The issuer of identity tokens", .serialized, .postgresFixture)
struct IdentityTokenIssuerTests {
    private static let issuer = "https://strato.example.com/api/public/identity"
    private static let discoveryPath = "/api/public/identity/.well-known/openid-configuration"

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Anyone can follow the issuer to its keys")
    func discovery() async throws {
        try await withApp { app in
            try await app.test(.GET, Self.discoveryPath) { #expect($0.status == .notFound) }
            try await app.test(.GET, "/api/public/identity/keys") { #expect($0.status == .notFound) }

            let source = MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: Data(#"{"keys":[]}"#.utf8))
            app.identityTokenIssuer = try IdentityTokenIssuer(issuer: Self.issuer, source: source, logger: app.logger)
            try await app.test(.GET, Self.discoveryPath) { response in
                #expect(response.status == .ok)
                let document = try response.content.decode(IdentityTokenIssuer.Discovery.self)
                #expect(document.issuer == Self.issuer)
                #expect(document.jwksURI == Self.issuer + "/keys")
            }
            try await app.test(.GET, "/api/public/identity/keys") { response in
                #expect(response.status == .ok)
                #expect(response.headers.contentType?.subType == "json")
                #expect(response.body.string == #"{"keys":[]}"#)
            }
        }
    }

    @Test("The last known keys stay while SPIRE can't be asked")
    func unreachable() async throws {
        let source = MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: Data("one".utf8))
        func made(maximumAge: TimeInterval) throws -> IdentityTokenIssuer {
            try IdentityTokenIssuer(
                issuer: Self.issuer, source: source, logger: Logger(label: "test"), maximumAge: maximumAge)
        }
        let (kept, fresh) = (try made(maximumAge: 600), try made(maximumAge: 0))
        #expect(try await kept.keys() == Data("one".utf8))
        #expect(try await fresh.keys() == Data("one".utf8))
        await source.setJWKS(Data("two".utf8))
        #expect(try await kept.keys() == Data("one".utf8))
        #expect(try await fresh.keys() == Data("two".utf8))
        await source.setUnreachable(true)
        #expect(try await fresh.keys() == Data("two".utf8))
        let new = try made(maximumAge: 0)
        await #expect(throws: (any Error).self) { try await new.keys() }
    }

    @Test(
        "An issuer that doesn't lead here is refused",
        arguments: [
            "strato.example.com/api/public/identity", "https://strato.example.com",
            "https://strato.example.com/api/public/identity/", "https://strato.example.com/api/public/identity?a=b",
            "ftp://strato.example.com/api/public/identity", "https:///api/public/identity",
        ])
    func invalid(issuer: String) {
        #expect(throws: IdentityTokenIssuer.InvalidIssuer.self) {
            try IdentityTokenIssuer(
                issuer: issuer, source: MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: Data()),
                logger: Logger(label: "test"))
        }
    }
}
