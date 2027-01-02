import StratoShared
import Testing

@Suite("Service bucket role issuers")
struct ObjectStorageIssuerTests {
    @Test("HTTPS discovery paths support unreserved characters without relaxing the authority or policy")
    func discoveryPath() {
        #expect(DesiredObjectRole.supportsIssuer("https://example.com/~tenant/api/public/identity"))
        #expect(DesiredObjectRole.supportsIssuer("https://example.com:8443/a-b.c_d~1/api/public/identity"))
        #expect(DesiredObjectRole.supportsIssuer("https://example.com/api/public/identity"))
        for invalid in [
            "http://example.com/~tenant/api/public/identity",
            "https://~tenant.example.com/api/public/identity",
            "https://user@example.com/~tenant/api/public/identity",
            "https://example.com/~tenant/api/public/identity?x",
            "https://example.com/~tenant/api/public/identity#fragment",
            "https://example.com/~tenant/other",
            "https://example.com/*/api/public/identity",
            "https://example.com/tenant space/api/public/identity",
        ] {
            #expect(!DesiredObjectRole.supportsIssuer(invalid))
        }
    }
}
