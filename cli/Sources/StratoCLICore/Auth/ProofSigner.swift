import Foundation
import HTTPTypes
import OpenAPIRuntime
import StratoShared
import Synchronization

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Signs requests with the key of a login (DPoP, RFC 9449).
///
/// A proof fits one request: its method, its address and its token. The control
/// plane takes each only once, so a repeated request needs a new one.
public final class ProofSigner: Sendable {
    static let header = "DPoP"
    static let refusal = "invalid_dpop_proof"

    private let encodedHeader: String
    private let sign: @Sendable (Data) throws -> Data
    /// How far the control plane's clock is ahead of the one here.
    private let clockOffset = Mutex<TimeInterval>(0)

    private struct Header: Encodable {
        let typ = "dpop+jwt"
        let alg = "ES256"
        let jwk: Key

        struct Key: Encodable {
            let kty = "EC"
            let crv = "P-256"
            let x: String
            let y: String
        }
    }

    private struct Claims: Encodable {
        let jti: String
        let htm: String
        let htu: String
        let iat: Int
        let ath: String?
    }

    public init(_ key: DeviceKey) throws {
        let (publicKey, sign) = try key.load()
        self.sign = sign
        encodedHeader = try Self.encode(
            Header(jwk: .init(x: Base64URL.encode(publicKey.prefix(32)), y: Base64URL.encode(publicKey.suffix(32)))))
    }

    func proof(method: String, url: URL, accessToken: String? = nil) throws -> String {
        let now = Date().addingTimeInterval(clockOffset.withLock { $0 })
        let claims = try Self.encode(
            Claims(
                jti: UUID().uuidString, htm: method, htu: try Self.target(of: url),
                iat: Int(now.timeIntervalSince1970),
                ath: accessToken.map { Base64URL.encode(Data(SHA256.hash(data: Data($0.utf8)))) }))
        let signed = "\(encodedHeader).\(claims)"
        do {
            return "\(signed).\(Base64URL.encode(try sign(Data(signed.utf8))))"
        } catch {
            throw DeviceKey.unusable(error)
        }
    }

    /// Takes the time from the `Date` header of a refusal, so that a wrong
    /// clock here doesn't stop the next attempt.
    func adjustClock(to date: String?) {
        guard let date, let there = Self.dates.date(from: date) else { return }
        clockOffset.withLock { $0 = there.timeIntervalSinceNow }
    }

    private static let dates = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Base64URL.encode(try encoder.encode(value))
    }

    /// The address without query and fragment. A WebSocket starts as an
    /// ordinary HTTP request, and that is what the control plane sees.
    private static func target(of url: URL) throws -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            throw CLIError.network("Could not sign a request to \(url.absoluteString)")
        }
        components.percentEncodedQuery = nil
        components.fragment = nil
        switch components.scheme?.lowercased() {
        case "wss": components.scheme = "https"
        case "ws": components.scheme = "http"
        default: break
        }
        guard let target = components.string else {
            throw CLIError.network("Could not sign a request to \(url.absoluteString)")
        }
        return target
    }
}

/// What one login adds to a request.
public struct RequestAuthorization: Sendable {
    public let accessToken: String
    /// `nil` for logins from before there were keys, and for control planes
    /// that don't know them. Their tokens are bearer tokens.
    let signer: ProofSigner?

    /// The headers for one attempt at one request. Ask again for the next.
    public func headers(method: String, url: URL) throws -> [(name: String, value: String)] {
        guard let signer else { return [("Authorization", "Bearer \(accessToken)")] }
        return [
            ("Authorization", "DPoP \(accessToken)"),
            (ProofSigner.header, try signer.proof(method: method, url: url, accessToken: accessToken)),
        ]
    }

    /// Whether an answer refuses the proof and not the token. If so, a new
    /// proof may do, which then carries the control plane's time.
    func proofWasRefused(status: Int, header: (String) -> String?) -> Bool {
        guard let signer, status == 401, header("WWW-Authenticate")?.contains(ProofSigner.refusal) == true
        else { return false }
        signer.adjustClock(to: header("Date"))
        return true
    }
}

/// The authorization of one request over its attempts. After a `401` the
/// request is worth repeating once with a new proof, if that was the reason,
/// and once with a new token.
struct AuthorizationAttempts {
    private let session: CredentialSession
    private(set) var current: RequestAuthorization
    private var hasSignedAgain = false
    private var hasRefreshed = false

    init(session: CredentialSession) async throws {
        self.session = session
        current = try await session.authorization()
    }

    /// Whether to send the request again, with the headers that `current` gives
    /// now.
    mutating func shouldRepeat(status: Int, header: (String) -> String?) async throws -> Bool {
        guard status == 401 else { return false }
        if current.proofWasRefused(status: status, header: header) {
            defer { hasSignedAgain = true }
            return !hasSignedAgain
        }
        guard !hasRefreshed else { return false }
        hasRefreshed = true
        current = try await session.renewedAuthorization(replacing: current)
        return true
    }
}

/// Adds proofs to the requests that get and renew tokens.
struct TokenProofMiddleware: ClientMiddleware {
    let signer: ProofSigner

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var bytes: Data?
        if let body { bytes = try await Data(collecting: body, upTo: URLSessionClientTransport.maxBodyBytes) }
        let url = try URLSessionClientTransport.url(baseURL: baseURL, request: request)

        for isLast in [false, true] {
            var signed = request
            signed.headerFields[.dpop] = try signer.proof(method: request.method.rawValue, url: url)
            let (response, body) = try await next(signed, bytes.map { HTTPBody($0) }, baseURL)
            guard response.status.code == 400, let body else { return (response, body) }

            let answer = try await Data(collecting: body, upTo: ErrorMappingMiddleware.maxErrorBodyBytes)
            guard let refusal = try? JSONDecoder().decode(Refusal.self, from: answer),
                refusal.error == ProofSigner.refusal
            else { return (response, HTTPBody(answer)) }
            // Not handed on, because a refused proof says nothing about the
            // login, which the caller would throw away.
            if isLast { throw CLIError.api(status: 400, message: refusal.error_description ?? refusal.error) }
            signer.adjustClock(to: response.headerFields[.date])
        }
        preconditionFailure("The last attempt returns or throws")
    }

    private struct Refusal: Decodable {
        let error: String
        let error_description: String?
    }
}

extension HTTPField.Name {
    static let dpop = Self(ProofSigner.header)!
}
