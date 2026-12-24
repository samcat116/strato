import AsyncHTTPClient
import Foundation
import NIOCore
import NIOSSL
import Vapor

/// The parts of OpenBao's API that Strato uses to have certificates signed
/// (ADR 0018).
///
/// OpenBao generates every organization's key and never gives one out. What this
/// client may do there is set by the server's own configuration
/// (`openbao.hcl`), not here: create an organization's signer, read its
/// certificate, and have a short-lived leaf signed. HashiCorp Vault answers the
/// same calls.
actor KeyServiceClient {
    struct Configuration: Sendable {
        let address: URL
        let secret: String
        /// PEM roots for `address`. Nil trusts the system's.
        let trustRoots: [NIOSSLCertificate]?
    }

    enum Failure: Error, CustomStringConvertible {
        case status(UInt, [String])
        case unreadableAnswer

        var description: String {
            switch self {
            case .status(let code, let errors):
                "The key service answered \(code): \(errors.joined(separator: "; "))"
            case .unreadableAnswer: "The key service's answer could not be read"
            }
        }
    }

    /// An organization's certificate authority, as OpenBao describes it.
    struct Issuer: Decodable, Sendable {
        let certificate: String
    }

    struct SignedCertificate: Decodable, Sendable {
        let certificate: String
    }

    static let engine = "guest-pki"
    static let role = "guest"
    private static let requestTimeout: TimeAmount = .seconds(10)
    private static let maximumAnswerBytes = 1 << 20

    private let configuration: Configuration
    private let http: HTTPClient
    private var token: (value: String, renewAt: Date)?

    init(configuration: Configuration, http: HTTPClient) {
        self.configuration = configuration
        self.http = http
    }

    /// The certificate of the signer called `name`, which is created when there
    /// is none. Safe to call again, and from several replicas at once.
    func issuer(named name: String, trustDomain: String, lifetime: TimeInterval) async throws -> Issuer {
        do {
            return try await send(.GET, "\(Self.engine)/issuer/\(name)/json")
        } catch Failure.status(let code, _) where code == 500 || code == 404 {
            // OpenBao answers 500 for "no such issuer", as it does for its own
            // faults. Creating is safe either way: it refuses a name in use.
        }

        struct Root: Encodable {
            let issuer_name: String
            let key_name: String
            let key_type = "ec"
            let key_bits = 256
            let organization = "Strato"
            let common_name: String
            let exclude_cn_from_sans = true
            let uri_sans: String
            let max_path_length = 0
            let ttl: String
        }
        do {
            // "internal" is the kind of key that OpenBao keeps to itself.
            return try await send(
                .POST, "\(Self.engine)/issuers/generate/root/internal",
                Root(
                    issuer_name: name, key_name: name, common_name: trustDomain,
                    uri_sans: "spiffe://\(trustDomain)", ttl: "\(Int(lifetime))s"))
        } catch Failure.status(400, let errors) {
            // Another replica may have created it in between.
            do {
                return try await send(.GET, "\(Self.engine)/issuer/\(name)/json")
            } catch {
                throw Failure.status(400, errors)
            }
        }
    }

    func sign(
        issuer name: String, request pem: String, spiffeID: String, lifetime: TimeInterval
    ) async throws -> SignedCertificate {
        struct Leaf: Encodable {
            let csr: String
            let uri_sans: String
            let ttl: String
        }
        return try await send(
            .POST, "\(Self.engine)/issuer/\(name)/sign/\(Self.role)",
            Leaf(csr: pem, uri_sans: spiffeID, ttl: "\(Int(lifetime))s"))
    }

    // MARK: - Transport

    private struct Envelope<Value: Decodable>: Decodable { let data: Value }
    private struct Errors: Decodable { let errors: [String]? }
    private struct Nothing: Encodable {}

    private func send<Answer: Decodable>(_ method: HTTPMethod, _ path: String) async throws -> Answer {
        try await send(method, path, Nothing?.none)
    }

    private func send<Body: Encodable & Sendable, Answer: Decodable>(
        _ method: HTTPMethod, _ path: String, _ body: Body?
    ) async throws -> Answer {
        let presented = try await currentToken()
        let bytes: Data
        do {
            bytes = try await perform(method, path, body, token: presented)
        } catch Failure.status(403, _) {
            // The token may predate a restart or a restored backup.
            if token?.value == presented { token = nil }
            bytes = try await perform(method, path, body, token: try await currentToken())
        }
        guard let answer = try? JSONDecoder().decode(Envelope<Answer>.self, from: bytes) else {
            throw Failure.unreadableAnswer
        }
        return answer.data
    }

    private func currentToken() async throws -> String {
        if let token, token.renewAt > Date() { return token.value }

        struct Login: Encodable {
            let role_id = "control-plane"
            let secret_id: String
        }
        struct Answer: Decodable {
            struct Auth: Decodable {
                let client_token: String
                let lease_duration: Int
            }
            let auth: Auth
        }
        let bytes = try await perform(
            .POST, "auth/approle/login", Login(secret_id: configuration.secret), token: nil)
        guard let auth = try? JSONDecoder().decode(Answer.self, from: bytes).auth else {
            throw Failure.unreadableAnswer
        }
        token = (auth.client_token, Date().addingTimeInterval(Double(auth.lease_duration) * 0.8))
        return auth.client_token
    }

    private func perform<Body: Encodable & Sendable>(
        _ method: HTTPMethod, _ path: String, _ body: Body?, token: String?
    ) async throws -> Data {
        var request = HTTPClientRequest(
            url: configuration.address.appendingPathComponent("v1/\(path)").absoluteString)
        request.method = method
        if let token { request.headers.add(name: "X-Vault-Token", value: token) }
        if let body {
            request.headers.add(name: "content-type", value: "application/json")
            request.body = .bytes(ByteBuffer(bytes: try JSONEncoder().encode(body)))
        }
        if let trustRoots = configuration.trustRoots {
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.trustRoots = .certificates(trustRoots)
            request.tlsConfiguration = tls
        }
        let response = try await http.execute(request, timeout: Self.requestTimeout)
        let bytes = Data(try await response.body.collect(upTo: Self.maximumAnswerBytes).readableBytesView)
        guard response.status == .ok else {
            let errors = (try? JSONDecoder().decode(Errors.self, from: bytes))?.errors ?? []
            throw Failure.status(response.status.code, errors)
        }
        return bytes
    }
}

extension KeyServiceClient.Configuration {
    /// Nil when no key service is configured. Throws on half a configuration,
    /// which would otherwise show up only when someone asks for a certificate.
    static func fromConfiguration(_ configuration: ControlPlaneConfiguration) throws -> Self? {
        guard let raw = configuration.string(.keyServiceAddress), !raw.isEmpty else { return nil }
        guard let secret = configuration.string(.keyServiceSecret), !secret.isEmpty else {
            throw KeyServiceConfigurationError.missingSecret
        }
        guard let address = URL(string: raw), let host = address.host,
            address.scheme == "https"
                || (address.scheme == "http" && ["127.0.0.1", "::1", "localhost"].contains(host))
        else { throw KeyServiceConfigurationError.invalidAddress(raw) }
        let path = configuration.string(.keyServiceCACertPath) ?? ""
        return Self(
            address: address, secret: secret,
            trustRoots: path.isEmpty ? nil : try NIOSSLCertificate.fromPEMFile(path))
    }
}

enum KeyServiceConfigurationError: Error, LocalizedError {
    case missingSecret
    case invalidAddress(String)

    var errorDescription: String? {
        switch self {
        case .missingSecret: "KEY_SERVICE_ADDRESS is set, but KEY_SERVICE_SECRET is not"
        case .invalidAddress(let raw):
            "KEY_SERVICE_ADDRESS must be an https:// URL, or http:// on this host only, got: \(raw)"
        }
    }
}
