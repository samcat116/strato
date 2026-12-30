import Crypto
import Fluent
import Foundation
import JWT
import Vapor

// OIDC data-transfer objects and JWT/JWKS crypto types, relocated out of
// OIDCController to keep the controller focused on request handling.

// MARK: - OIDC Discovery Document

struct OIDCDiscoveryDocument: Content {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    let userinfoEndpoint: String?
    let endSessionEndpoint: String?
    let jwksURI: String
    let responseTypesSupported: [String]
    let subjectTypesSupported: [String]
    let idTokenSigningAlgValuesSupported: [String]
    var tokenEndpointAuthMethodsSupported: [String]?

    private enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case userinfoEndpoint = "userinfo_endpoint"
        case endSessionEndpoint = "end_session_endpoint"
        case jwksURI = "jwks_uri"
        case responseTypesSupported = "response_types_supported"
        case subjectTypesSupported = "subject_types_supported"
        case idTokenSigningAlgValuesSupported = "id_token_signing_alg_values_supported"
        case tokenEndpointAuthMethodsSupported = "token_endpoint_auth_methods_supported"
    }
}

// MARK: - Client authentication

/// How Strato shows its client secret to a provider's token endpoint.
enum OIDCClientAuthentication: String, Codable, Sendable {
    /// In the form, as `client_id` and `client_secret`.
    case post = "client_secret_post"
    /// In an HTTP Basic header.
    case basic = "client_secret_basic"

    /// The methods to try, in order.
    ///
    /// Providers that take both keep getting the form, as they always did. One that
    /// doesn't say what it takes should take Basic (OpenID Connect Discovery 1.0,
    /// section 3), but not everyone keeps to that, so the form comes first and Basic
    /// follows if the provider refuses it.
    static func toTry(supported: [String]?) -> [OIDCClientAuthentication] {
        let supported = (supported ?? []).compactMap(OIDCClientAuthentication.init)
        if supported.contains(.post) { return [.post] }
        return supported.contains(.basic) ? [.basic] : [.post, .basic]
    }

    /// The name and password of HTTP Basic are form-encoded first (RFC 6749, section
    /// 2.3.1), so that a colon in the client ID doesn't end it.
    static func basicHeader(clientID: String, secret: String) -> String {
        let credentials = [clientID, secret].map(formEncode).joined(separator: ":")
        return "Basic " + Data(credentials.utf8).base64EncodedString()
    }

    private static func formEncode(_ text: String) -> String {
        text.utf8.map { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."),
                UInt8(ascii: "_"), UInt8(ascii: "*"):
                String(UnicodeScalar(byte))
            case UInt8(ascii: " "): "+"
            default: String(format: "%%%02X", byte)
            }
        }.joined()
    }
}

/// What a token endpoint says when it refuses (RFC 6749, section 5.2).
struct OIDCTokenError: Content {
    let error: String
}

// MARK: - OIDC Authentication Data Structures

/// The token endpoint response. Any `refresh_token` the IdP returns is
/// deliberately ignored: the Vapor session is the sole credential lifetime —
/// the control plane never calls IdP APIs after login completes, so a
/// persisted refresh token would be a stored credential with no consumer.
struct OIDCTokenResponse: Content {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let idToken: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case idToken = "id_token"
    }
}

/// The `aud` (audience) claim. Per RFC 7519 §4.1.3 it may be encoded as a
/// single string or an array of strings, so we accept both. We decode it
/// ourselves rather than using JWTKit's `AudienceClaim`, whose initializer
/// `precondition`s on a non-empty array — a token with `aud: []` would *trap*
/// the process during decode instead of throwing, crashing the login callback
/// past its `do/catch`. Here an empty (or otherwise non-matching) audience is
/// just a value the audience check rejects, so it fails the login cleanly.
struct OIDCAudienceClaim: Codable, Sendable, ExpressibleByStringLiteral {
    let values: [String]

    init(values: [String]) { self.values = values }
    init(stringLiteral value: String) { self.values = [value] }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            self.values = [single]
        } else {
            self.values = try container.decode([String].self)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if values.count == 1 {
            try container.encode(values[0])
        } else {
            try container.encode(values)
        }
    }
}

struct OIDCIDTokenClaims: Content, JWTPayload {
    let iss: String  // Issuer
    let sub: String  // Subject
    let aud: OIDCAudienceClaim  // Audience — a single string or an array (RFC 7519 §4.1.3)
    let exp: ExpirationClaim  // Expiration time
    let iat: IssuedAtClaim  // Issued at
    let azp: String?  // Authorized party (OIDC Core §3.1.3.7) — must be our client ID when present
    let nonce: String?
    let email: String?
    let emailVerified: Bool?
    let name: String?
    let preferredUsername: String?

    func verify(using algorithm: some JWTAlgorithm) async throws {
        try self.exp.verifyNotExpired()
    }

    private enum CodingKeys: String, CodingKey {
        case iss, sub, aud, exp, iat, azp, nonce, email, name
        case emailVerified = "email_verified"
        case preferredUsername = "preferred_username"
    }
}

/// The subset of the OIDC UserInfo endpoint response we consult. Fetched to
/// recover claims that IdPs omit from the ID token: `email_verified`, and the
/// profile claims for providers like Discord whose ID token carries only
/// `sub`. `sub` is required so the caller can enforce the OIDC 5.3.2 rule that
/// the UserInfo subject must match the ID token subject before trusting any of
/// its claims.
struct OIDCUserInfoResponse: Content {
    let sub: String
    let email: String?
    let emailVerified: Bool?
    let name: String?
    let preferredUsername: String?
    let nickname: String?

    private enum CodingKeys: String, CodingKey {
        case sub, email, name, nickname
        case emailVerified = "email_verified"
        case preferredUsername = "preferred_username"
    }
}

struct OIDCUserInfo {
    let subject: String
    let email: String?
    /// Whether the IdP asserts the email is verified. Only a verified email may
    /// be used to link an OIDC identity to an existing account (see
    /// `OIDCIdentityService.resolveUser`); an unverified/attacker-asserted email
    /// must not match a victim's account.
    let emailVerified: Bool
    let name: String?
    let preferredUsername: String?
    /// Values of the provider's configured groups claim (empty when the
    /// provider has no groups claim configured or the token omits it).
    var groupValues: [String] = []
}

// MARK: - ID Token Header

/// The decoded JOSE header of an ID token, parsed to pin the signature
/// algorithm (see `OIDCTokenVerification.requireAllowedAlgorithm`) before
/// JWTKit verifies the signature. All fields optional: `typ` is commonly
/// omitted by IdPs, and a missing `alg` is rejected by the allow-list check
/// rather than as a decode failure. Key material itself is handled by JWTKit's
/// JWK/JWKS types. (Named `IDTokenHeader` rather than `JWTHeader` because
/// JWTKit 5 exports a `JWTHeader` type of its own.)
struct IDTokenHeader: Codable {
    let alg: String?
    let typ: String?
    let kid: String?
}
