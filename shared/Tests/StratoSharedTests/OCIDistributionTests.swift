import Foundation
import StratoShared
import Testing

@Suite("OCI distribution")
struct OCIDistributionTests {
    @Test("Manifest negotiation advertises the same ordered OCI and Docker types")
    func manifestTypes() {
        let expected = [
            "application/vnd.oci.image.index.v1+json",
            "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.list.v2+json",
            "application/vnd.docker.distribution.manifest.v2+json",
        ]
        #expect(OCIMediaType.manifestAcceptHeader == expected.joined(separator: ", "))
    }

    private func decode(_ json: String) throws -> RegistryPullToken.Response {
        try JSONDecoder().decode(RegistryPullToken.Response.self, from: Data(json.utf8))
    }

    @Test("A missing token lifetime defaults to 60 seconds with a strict 30-second reuse margin")
    func tokenLifetime() throws {
        let receivedAt = Date(timeIntervalSince1970: 100)
        let response = try decode(#"{"access_token":"alternate"}"#)
        let token = try #require(response.pullToken(receivedAt: receivedAt))
        #expect(token.token == "alternate")
        #expect(token.expiresAt == receivedAt.addingTimeInterval(60))
        #expect(token.isReusable(at: receivedAt.addingTimeInterval(29)))
        #expect(!token.isReusable(at: receivedAt.addingTimeInterval(30)))
        #expect(!token.isReusable(at: token.expiresAt))
    }

    @Test("The primary token takes precedence and only absent values fall back")
    func tokenSelection() throws {
        let receivedAt = Date(timeIntervalSince1970: 100)
        let response = try decode(#"{"token":"first","access_token":"second","expires_in":300}"#)
        let token = try #require(response.pullToken(receivedAt: receivedAt))
        #expect(token.token == "first")
        #expect(token.expiresAt == receivedAt.addingTimeInterval(300))
        #expect(try decode(#"{"token":"","access_token":"second"}"#).pullToken() == nil)
        #expect(try decode("{}").pullToken() == nil)
        #expect(throws: DecodingError.self) {
            _ = try decode(#"{"token":"first","expires_in":"300"}"#)
        }
    }

    @Test("Cache entries follow the registry, repository and user across tag changes")
    func tokenCacheKey() {
        func key(_ registry: String, _ repository: String, _ tag: String, _ user: String?) -> RegistryPullToken.CacheKey
        {
            let ref = OCIImageReference(registry: registry, repository: repository, tag: tag)
            return RegistryPullToken.CacheKey(reference: ref, username: user)
        }
        let original = key("ghcr.io", "acme/app", "v1", "alice")
        #expect(original == key("ghcr.io", "acme/app", "v2", "alice"))
        #expect(original != key("example.org", "acme/app", "v1", "alice"))
        #expect(original != key("ghcr.io", "acme/worker", "v1", "alice"))
        #expect(original != key("ghcr.io", "acme/app", "v1", nil))
    }

    @Test("Only HTTPS and loopback HTTP realms may receive credentials")
    func tokenRealms() {
        #expect(OCIAuthChallenge.realmAllowsCredentials(scheme: "HTTPS", host: "auth.example.org"))
        #expect(OCIAuthChallenge.realmAllowsCredentials(scheme: "http", host: "localhost"))
        #expect(OCIAuthChallenge.realmAllowsCredentials(scheme: "HTTP", host: "127.0.0.1"))
        #expect(!OCIAuthChallenge.realmAllowsCredentials(scheme: "http", host: "auth.example.org"))
        #expect(!OCIAuthChallenge.realmAllowsCredentials(scheme: "http", host: nil))
        #expect(!OCIAuthChallenge.realmAllowsCredentials(scheme: "ftp", host: "localhost"))
    }
}
