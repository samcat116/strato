import Testing
import Foundation
import Vapor
@testable import App

@Suite("OIDCValidation Tests")
struct OIDCValidationTests {

    // MARK: - HTTPS URL validation

    @Test("isValidHTTPSURL accepts https URLs with a host")
    func testValidHTTPS() {
        #expect(OIDCValidation.isValidHTTPSURL("https://accounts.google.com/.well-known/openid-configuration"))
        #expect(OIDCValidation.isValidHTTPSURL("https://example.com"))
    }

    @Test("isValidHTTPSURL rejects non-https, hostless, or malformed URLs")
    func testInvalidHTTPS() {
        #expect(!OIDCValidation.isValidHTTPSURL("http://example.com"))
        #expect(!OIDCValidation.isValidHTTPSURL("ftp://example.com"))
        #expect(!OIDCValidation.isValidHTTPSURL("https://"))
        #expect(!OIDCValidation.isValidHTTPSURL("not a url"))
    }

    // MARK: - validateDiscoveredEndpoints

    private func discovery(tokenEndpoint: String) -> OIDCDiscoveryDocument {
        OIDCDiscoveryDocument(
            issuer: "https://idp.example.com",
            authorizationEndpoint: "https://idp.example.com/authorize",
            tokenEndpoint: tokenEndpoint,
            userinfoEndpoint: nil,
            endSessionEndpoint: nil,
            jwksURI: "https://idp.example.com/.well-known/jwks.json",
            responseTypesSupported: ["code"],
            subjectTypesSupported: ["public"],
            idTokenSigningAlgValuesSupported: ["RS256"]
        )
    }

    @Test("validateDiscoveredEndpoints accepts an all-HTTPS document")
    func testDiscoveredEndpointsValid() throws {
        try OIDCValidation.validateDiscoveredEndpoints(discovery(tokenEndpoint: "https://idp.example.com/token"))
    }

    @Test("validateDiscoveredEndpoints rejects an http token endpoint")
    func testDiscoveredEndpointsInsecure() {
        // The token endpoint receives the client secret, so a discovery
        // document must not be able to downgrade it to http.
        #expect(throws: Error.self) {
            try OIDCValidation.validateDiscoveredEndpoints(
                self.discovery(tokenEndpoint: "http://idp.example.com/token"))
        }
    }

    // MARK: - validateIssuer

    @Test(
        "A discovery document has to name the issuer that its URL belongs to",
        arguments: [
            ("https://idp.example.com", "https://idp.example.com/.well-known/openid-configuration", true),
            ("https://idp.example.com/", "https://IDP.example.com:443/.well-known/openid-configuration", true),
            ("https://idp.example.com/a", "https://idp.example.com/a/.well-known/openid-configuration", true),
            ("https://idp.example.com/a", "https://idp.example.com/.well-known/oauth-authorization-server/a", true),
            ("https://x.okta.com", "https://x.okta.com/.well-known/openid-configuration?client_id=1", true),
            ("https://idp.example.com/INVALID", "https://idp.example.com/.well-known/openid-configuration", false),
            ("https://idp.example.com/b", "https://idp.example.com/a/.well-known/openid-configuration", false),
            ("https://evil.example.com", "https://idp.example.com/.well-known/openid-configuration", false),
            (
                "https://login.microsoftonline.com/x/v2.0", "https://idp.example.com/.well-known/openid-configuration",
                false
            ),
            ("https://idp.example.com", "https://idp.example.com/discovery", false),
            ("https://idp.example.com", "https://idp.example.com/.well-known/openid-configuration-2", false),
        ])
    func issuerOfDiscovery(issuer: String, url: String, isValid: Bool) {
        #expect(validates(issuer: issuer, url: url) == isValid)
    }

    /// Microsoft's documents name a tenant by its ID, whatever the URL calls it.
    @Test(
        "Microsoft's shared and named tenants keep working",
        arguments: [
            ("https://login.microsoftonline.com/{tenantid}/v2.0", "login.microsoftonline.com/common/v2.0"),
            ("https://login.microsoftonline.com/{tenantid}/v2.0", "login.microsoftonline.com/organizations/v2.0"),
            (
                "https://login.microsoftonline.com/9188040d-6c67-4c5b-b112-36a304b66dad/v2.0",
                "login.microsoftonline.com/consumers/v2.0"
            ),
            (
                "https://login.microsoftonline.com/0b1f9851-1bf0-433f-aec3-cb9272f093dc/v2.0",
                "login.microsoftonline.com/contoso.onmicrosoft.com/v2.0"
            ),
            ("https://sts.windows.net/{tenantid}/", "login.microsoftonline.com/common"),
            (
                "https://contoso.b2clogin.com/0b1f9851-1bf0-433f-aec3-cb9272f093dc/v2.0/",
                "contoso.b2clogin.com/contoso.onmicrosoft.com/b2c_1_signin/v2.0"
            ),
        ])
    func microsoftIssuers(issuer: String, base: String) {
        #expect(validates(issuer: issuer, url: "https://\(base)/.well-known/openid-configuration"))
        #expect(!validates(issuer: "https://evil.example.com", url: "https://\(base)/.well-known/openid-configuration"))
    }

    private func validates(issuer: String, url: String) -> Bool {
        let document = OIDCDiscoveryDocument(
            issuer: issuer, authorizationEndpoint: "", tokenEndpoint: "", userinfoEndpoint: nil,
            endSessionEndpoint: nil, jwksURI: "", responseTypesSupported: [], subjectTypesSupported: [],
            idTokenSigningAlgValuesSupported: [])
        return (try? OIDCValidation.validateIssuer(of: document, fetchedFrom: url)) != nil
    }

    // MARK: - validateURLFields

    private func request(discoveryURL: String? = nil, jwksURI: String? = nil) -> CreateOIDCProviderRequest {
        CreateOIDCProviderRequest(
            name: "p", clientID: "c", clientSecret: "s",
            discoveryURL: discoveryURL, authorizationEndpoint: nil, tokenEndpoint: nil,
            userinfoEndpoint: nil, jwksURI: jwksURI, scopes: nil, enabled: nil,
            groupsClaim: nil, groupMappings: nil, adminClaimValues: nil, defaultRoleID: nil
        )
    }

    @Test("validateURLFields passes when endpoints are valid or absent")
    func testValidateURLFieldsValid() throws {
        try OIDCValidation.validateURLFields(request: request())
        try OIDCValidation.validateURLFields(request: request(discoveryURL: "https://issuer.example.com"))
    }

    @Test("validateURLFields rejects a non-https endpoint")
    func testValidateURLFieldsInvalid() {
        #expect(throws: Abort.self) {
            try OIDCValidation.validateURLFields(request: request(discoveryURL: "http://issuer.example.com"))
        }
        #expect(throws: Abort.self) {
            try OIDCValidation.validateURLFields(request: request(jwksURI: "http://issuer.example.com/jwks"))
        }
    }

    // MARK: - base64url decoding

    @Test("decodeBase64URLSafe throws on invalid input")
    func testDecodeBase64URLSafeInvalid() {
        #expect(throws: Abort.self) {
            try OIDCValidation.decodeBase64URLSafe("@@@not-base64@@@")
        }
    }

    // MARK: - SSRF allow-lists

    /// The trap this closes: an operator who sets
    /// `OIDC_DISCOVERY_ALLOWED_SUFFIXES=example.com` (no leading dot) used to be
    /// allowing `evilexample.com` too, because the match was a bare `hasSuffix`.
    /// Entries now match on label boundaries either way.
    @Test("suffix matching respects label boundaries, with or without a leading dot")
    func testHostMatchesSuffix() {
        // No leading dot: the domain and its subdomains, nothing that merely
        // ends with the same characters.
        #expect(OIDCValidation.hostMatchesSuffix("example.com", suffix: "example.com"))
        #expect(OIDCValidation.hostMatchesSuffix("id.example.com", suffix: "example.com"))
        #expect(!OIDCValidation.hostMatchesSuffix("evilexample.com", suffix: "example.com"))
        #expect(!OIDCValidation.hostMatchesSuffix("example.com.evil.net", suffix: "example.com"))

        // Leading dot keeps its existing meaning: subdomains only.
        #expect(OIDCValidation.hostMatchesSuffix("acme.okta.com", suffix: ".okta.com"))
        #expect(!OIDCValidation.hostMatchesSuffix("evilokta.com", suffix: ".okta.com"))
        #expect(!OIDCValidation.hostMatchesSuffix("okta.com", suffix: ".okta.com"))

        // DNS is case-insensitive.
        #expect(OIDCValidation.hostMatchesSuffix("ACME.Okta.com", suffix: ".okta.com"))
    }

    @Test("parseAllowList splits on commas and semicolons, trimming and dropping empties")
    func testParseAllowList() {
        #expect(OIDCValidation.parseAllowList("a.com, b.com ; c.com") == ["a.com", "b.com", "c.com"])
        #expect(OIDCValidation.parseAllowList("  only.com  ") == ["only.com"])
        #expect(OIDCValidation.parseAllowList(",; ,") == [])
    }

    // MARK: - issuerMatches

    @Test("issuerMatches accepts an exact issuer and rejects a different one")
    func testIssuerExact() {
        #expect(OIDCValidation.issuerMatches(expected: "https://idp.example.com", actual: "https://idp.example.com"))
        #expect(
            !OIDCValidation.issuerMatches(expected: "https://idp.example.com", actual: "https://evil.example.com"))
    }

    @Test("issuerMatches resolves a templated multi-tenant issuer to one path segment")
    func testIssuerTemplated() {
        let expected = "https://login.microsoftonline.com/{tenantid}/v2.0"
        // Concrete tenant GUID substituted in — the real Entra `common` case.
        #expect(
            OIDCValidation.issuerMatches(
                expected: expected,
                actual: "https://login.microsoftonline.com/9188040d-6c67-4c5b-b112-36a304b66dad/v2.0"))
        // Wrong host must still fail.
        #expect(
            !OIDCValidation.issuerMatches(
                expected: expected, actual: "https://evil.example.com/9188040d/v2.0"))
        // The wildcard is a single segment: it must not span extra `/` segments.
        #expect(
            !OIDCValidation.issuerMatches(
                expected: expected, actual: "https://login.microsoftonline.com/a/b/v2.0"))
        // A missing tenant segment must not match.
        #expect(
            !OIDCValidation.issuerMatches(
                expected: expected, actual: "https://login.microsoftonline.com//v2.0"))
    }

    @Test("issuerMatches does not treat regex metacharacters in the literal as patterns")
    func testIssuerLiteralIsEscaped() {
        // The `.` must match a literal dot, not any character.
        #expect(!OIDCValidation.issuerMatches(expected: "https://a.example.com", actual: "https://axexample.com"))
    }

    @Test("issuerMatches tolerates a single trailing-slash difference")
    func testIssuerTrailingSlash() {
        // A URL-derived issuer can't know whether the IdP uses a trailing slash
        // (Auth0 does, Google doesn't); both forms are the same issuer.
        #expect(
            OIDCValidation.issuerMatches(expected: "https://tenant.auth0.com", actual: "https://tenant.auth0.com/"))
        #expect(
            OIDCValidation.issuerMatches(expected: "https://tenant.auth0.com/", actual: "https://tenant.auth0.com"))
        // A genuine mismatch is still rejected even with slashes involved.
        #expect(!OIDCValidation.issuerMatches(expected: "https://a.example.com", actual: "https://b.example.com/"))
    }

    // MARK: - resolveEmailVerification

    @Test("A verified email in the ID token is trusted as-is")
    func testEmailVerifiedFromIDToken() {
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: "u@example.com", idTokenEmailVerified: true,
            userInfoEmail: nil, userInfoEmailVerified: nil)
        #expect(r.email == "u@example.com")
        #expect(r.verified)
    }

    @Test("UserInfo email_verified is merged when the ID token omits the flag")
    func testEmailVerifiedFromUserInfo() {
        // ID token carries the email but not email_verified; UserInfo asserts it
        // for the same address — the real case that blocked first logins.
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: "u@example.com", idTokenEmailVerified: nil,
            userInfoEmail: "u@example.com", userInfoEmailVerified: true)
        #expect(r.email == "u@example.com")
        #expect(r.verified)
    }

    @Test("UserInfo email_verified is ignored for a different address")
    func testEmailVerifiedUserInfoDifferentAddress() {
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: "u@example.com", idTokenEmailVerified: nil,
            userInfoEmail: "other@example.com", userInfoEmailVerified: true)
        #expect(r.email == "u@example.com")
        #expect(!r.verified)
    }

    @Test("An explicit false in the ID token is not overridden by UserInfo")
    func testEmailVerifiedExplicitFalseRespected() {
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: "u@example.com", idTokenEmailVerified: false,
            userInfoEmail: "u@example.com", userInfoEmailVerified: true)
        #expect(!r.verified)
    }

    @Test("Email is adopted from UserInfo when the ID token has none")
    func testEmailAdoptedFromUserInfo() {
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: nil, idTokenEmailVerified: nil,
            userInfoEmail: "u@example.com", userInfoEmailVerified: true)
        #expect(r.email == "u@example.com")
        #expect(r.verified)
    }

    @Test("ID-token email_verified does not vouch for a UserInfo-only email")
    func testIDTokenFlagDoesNotVerifyUserInfoOnlyEmail() {
        // An ID token asserting email_verified without an email claim refers
        // to no address; applying it to an email adopted from UserInfo would
        // mark an unverified address as verified and let it link to an
        // existing account.
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: nil, idTokenEmailVerified: true,
            userInfoEmail: "u@example.com", userInfoEmailVerified: nil)
        #expect(r.email == "u@example.com")
        #expect(!r.verified)

        // UserInfo's own flag for its own address is still honored.
        let verified = OIDCValidation.resolveEmailVerification(
            idTokenEmail: nil, idTokenEmailVerified: true,
            userInfoEmail: "u@example.com", userInfoEmailVerified: true)
        #expect(verified.verified)
    }

    @Test("No verification anywhere fails closed")
    func testEmailVerifiedNoneFailsClosed() {
        let r = OIDCValidation.resolveEmailVerification(
            idTokenEmail: "u@example.com", idTokenEmailVerified: nil,
            userInfoEmail: nil, userInfoEmailVerified: nil)
        #expect(!r.verified)
    }

    // MARK: - PKCE

    @Test("codeChallengeS256 matches the RFC 7636 appendix B vector")
    func testCodeChallengeKnownVector() {
        let challenge = OIDCValidation.codeChallengeS256(
            for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("generateCodeVerifier produces RFC 7636-compliant, unique verifiers")
    func testGenerateCodeVerifier() {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var seen = Set<String>()
        for _ in 0..<32 {
            let verifier = OIDCValidation.generateCodeVerifier()
            // 32 random bytes base64url-encode to exactly 43 characters, the
            // RFC 7636 minimum length.
            #expect(verifier.count == 43)
            #expect(verifier.unicodeScalars.allSatisfy { allowed.contains($0) })
            seen.insert(verifier)
        }
        #expect(seen.count == 32)
    }

    // MARK: - Base URL resolution

    @Test("resolveBaseURL returns the configured value when set")
    func testResolveBaseURLConfigured() throws {
        let url = try OIDCValidation.resolveBaseURL(
            configured: "https://cloud.example.com", environment: .production)
        #expect(url == "https://cloud.example.com")
    }

    @Test("resolveBaseURL throws in production when BASE_URL is unset or blank")
    func testResolveBaseURLProductionUnset() {
        // A silently-defaulted localhost base URL produces redirect URIs the
        // IdP rejects; production must fail loudly instead.
        #expect(throws: Error.self) {
            try OIDCValidation.resolveBaseURL(configured: nil, environment: .production)
        }
        #expect(throws: Error.self) {
            try OIDCValidation.resolveBaseURL(configured: "  ", environment: .production)
        }
    }

    @Test("resolveBaseURL falls back to localhost outside production")
    func testResolveBaseURLDevelopmentFallback() throws {
        let url = try OIDCValidation.resolveBaseURL(configured: nil, environment: .development)
        #expect(url == "http://localhost:8080")
    }

    // MARK: - resolveProfile

    @Test("ID-token profile claims win over UserInfo")
    func testProfileIDTokenWins() {
        let r = OIDCValidation.resolveProfile(
            idTokenName: "Token Name", idTokenPreferredUsername: "tokenuser",
            userInfoName: "Info Name", userInfoNickname: "nick", userInfoPreferredUsername: "infouser")
        #expect(r.name == "Token Name")
        #expect(r.preferredUsername == "tokenuser")
    }

    @Test("Profile is recovered from UserInfo when the ID token has only sub")
    func testProfileFromUserInfo() {
        // The Discord shape: bare ID token, display name in `nickname` and
        // username in `preferred_username` on the UserInfo response.
        let r = OIDCValidation.resolveProfile(
            idTokenName: nil, idTokenPreferredUsername: nil,
            userInfoName: nil, userInfoNickname: "Display Name", userInfoPreferredUsername: "discorduser")
        #expect(r.name == "Display Name")
        #expect(r.preferredUsername == "discorduser")
    }

    @Test("Name falls back to the merged preferred username as a last resort")
    func testProfileNameFallsBackToUsername() {
        let r = OIDCValidation.resolveProfile(
            idTokenName: nil, idTokenPreferredUsername: nil,
            userInfoName: nil, userInfoNickname: nil, userInfoPreferredUsername: "onlyuser")
        #expect(r.name == "onlyuser")
        #expect(r.preferredUsername == "onlyuser")
    }

    @Test("Absent claims everywhere resolve to nil, not empty strings")
    func testProfileAllAbsent() {
        let r = OIDCValidation.resolveProfile(
            idTokenName: nil, idTokenPreferredUsername: nil,
            userInfoName: nil, userInfoNickname: nil, userInfoPreferredUsername: nil)
        #expect(r.name == nil)
        #expect(r.preferredUsername == nil)
    }
}
