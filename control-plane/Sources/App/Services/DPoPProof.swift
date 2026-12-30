import Crypto
import Foundation
import StratoShared
import Vapor

/// What ties a token to the client it was given to (RFC 9449).
struct DPoPBinding: Equatable, Sendable {
    /// RFC 7638 thumbprint of the client's public key.
    let keyThumbprint: String
    /// The address of the control plane that the client signed in at, with the
    /// path that a proxy may serve it under. There can be several, and only
    /// some of them are configured, so a proof has to name this one or one of
    /// the configured ones. A proof made for another server can't be passed on
    /// to this one.
    let server: String

    init(keyThumbprint: String, server: String) {
        self.keyThumbprint = keyThumbprint
        self.server = server
    }

    /// As two columns of a database row, which are both set or both null.
    init?(keyThumbprint: String?, server: String?) {
        guard let keyThumbprint, let server else { return nil }
        self.init(keyThumbprint: keyThumbprint, server: server)
    }
}

/// Why a proof was not accepted. The client may try again with a new one.
struct InvalidDPoPProof: Error {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    /// The answer to a request for a resource (RFC 9449 §7.1).
    var abort: Abort {
        Abort(
            .unauthorized,
            headers: [
                "WWW-Authenticate":
                    #"DPoP algs="ES256", error="\#(DPoPProof.errorCode)", error_description="\#(reason)""#
            ],
            reason: reason)
    }
}

/// A signed statement, sent in the `DPoP` header, that whoever makes this one
/// request holds a private key (RFC 9449 §4). It knows nothing of where a
/// token comes from, so any kind of token can be bound to a key.
struct DPoPProof: Sendable {
    static let header = "DPoP"
    static let errorCode = "invalid_dpop_proof"

    /// How old a proof may be. Proxies may hold back an upload until they have
    /// all of it, so this is longer than a request normally takes.
    static let maximumAge: TimeInterval = 300
    /// How far the client's clock may be ahead.
    static let clockTolerance: TimeInterval = 60

    let binding: DPoPBinding
    let identifier: String

    private struct Header: Decodable {
        let typ: String
        let alg: String
        let jwk: Key
        let crit: [String]?

        struct Key: Decodable {
            let kty: String
            let crv: String
            let x: String
            let y: String
            /// A private key has no business here (§4.3).
            let d: String?
        }
    }

    private struct Claims: Decodable {
        let jti: String
        let htm: String
        let htu: String
        let iat: Double
        let ath: String?
    }

    /// Checks the proof that came with a request, and that it is its first use.
    ///
    /// - Parameters:
    ///   - accessToken: The token that the request presents, if it does.
    ///   - binding: What the token is bound to. `nil` where the client only
    ///     introduces its key.
    static func verify(
        _ request: Request, accessToken: String? = nil, boundTo binding: DPoPBinding? = nil
    ) async throws -> DPoPProof {
        let values = request.headers[header]
        guard let value = values.first else { throw InvalidDPoPProof("A DPoP proof is required") }
        guard values.count == 1 else { throw InvalidDPoPProof("Send one DPoP proof") }

        let proof = try DPoPProof(
            value, method: request.method.rawValue, path: request.url.path, accessToken: accessToken)
        if let binding {
            try proof.require(
                binding, orServers: CrossOriginRequestMiddleware.trustedOrigins(request.controlPlaneConfiguration))
        }
        guard await request.application.coordination.claimDPoPProof(proof) else {
            throw InvalidDPoPProof("The DPoP proof was used before")
        }
        return proof
    }

    /// The proof of a client that may or may not have a key.
    static func verifyIfPresent(_ request: Request) async throws -> DPoPProof? {
        guard request.headers.contains(name: header) else { return nil }
        return try await verify(request)
    }

    /// Whether this proof was made with the key that something is bound to.
    func require(_ binding: DPoPBinding, orServers trusted: Set<String> = []) throws {
        guard self.binding.keyThumbprint == binding.keyThumbprint else {
            throw InvalidDPoPProof("The DPoP proof was made with another key")
        }
        guard self.binding.server == binding.server || trusted.contains(self.binding.server) else {
            throw InvalidDPoPProof("The DPoP proof is for another server")
        }
    }

    init(_ value: String, method: String, path: String, accessToken: String?, now: Date = Date()) throws {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard value.utf8.count <= 8192, parts.count == 3,
            let header = Base64URL.decode(parts[0]).flatMap({ try? JSONDecoder().decode(Header.self, from: $0) }),
            let claims = Base64URL.decode(parts[1]).flatMap({ try? JSONDecoder().decode(Claims.self, from: $0) }),
            let signature = Base64URL.decode(parts[2])
        else { throw InvalidDPoPProof("The DPoP proof can't be read") }

        guard header.typ == "dpop+jwt", header.alg == "ES256", header.crit == nil,
            header.jwk.kty == "EC", header.jwk.crv == "P-256", header.jwk.d == nil,
            let x = Base64URL.decode(header.jwk.x), x.count == 32,
            let y = Base64URL.decode(header.jwk.y), y.count == 32,
            let key = try? P256.Signing.PublicKey(rawRepresentation: x + y)
        else { throw InvalidDPoPProof("The DPoP proof needs an ES256 signature and its public key") }

        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
            key.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8))
        else { throw InvalidDPoPProof("The signature of the DPoP proof is wrong") }

        let target = URI(string: claims.htu)
        let path = path.isEmpty ? "/" : path
        let targetPath = target.path.isEmpty ? "/" : target.path
        // A proxy may have removed the start of the path. It belongs to the
        // server's address then, which has to be the same every time.
        guard claims.htm == method, let origin = Self.origin(of: target), targetPath.hasSuffix(path)
        else { throw InvalidDPoPProof("The DPoP proof is for another request") }

        let age = now.timeIntervalSince1970 - claims.iat
        guard age <= Self.maximumAge, age >= -Self.clockTolerance else {
            throw InvalidDPoPProof("The DPoP proof is too old, or the client's clock is wrong")
        }
        guard (1...256).contains(claims.jti.utf8.count) else {
            throw InvalidDPoPProof("The DPoP proof needs an identifier")
        }
        if let accessToken {
            guard claims.ath == Base64URL.encode(Data(SHA256.hash(data: Data(accessToken.utf8)))) else {
                throw InvalidDPoPProof("The DPoP proof is for another token")
            }
        }

        binding = DPoPBinding(
            keyThumbprint: Self.thumbprint(x: x, y: y), server: origin + targetPath.dropLast(path.count))
        identifier = claims.jti
    }

    /// RFC 7638: the required members in alphabetical order, without spaces.
    /// Encoded again, since the client may have written the same key in
    /// more than one way.
    static func thumbprint(x: Data, y: Data) -> String {
        let key = #"{"crv":"P-256","kty":"EC","x":"\#(Base64URL.encode(x))","y":"\#(Base64URL.encode(y))"}"#
        return Base64URL.encode(Data(SHA256.hash(data: Data(key.utf8))))
    }

    private static func origin(of target: URI) -> String? {
        guard let scheme = target.scheme?.lowercased(), let host = target.host?.lowercased(), !host.isEmpty,
            target.userinfo == nil
        else { return nil }
        switch (scheme, target.port) {
        case ("https", nil), ("https", 443), ("http", nil), ("http", 80): return "\(scheme)://\(host)"
        case ("https", let port?), ("http", let port?): return "\(scheme)://\(host):\(port)"
        default: return nil
        }
    }
}

extension HTTPHeaders {
    /// The token of `Authorization: DPoP <token>`.
    var dpopAuthorization: String? {
        guard let value = first(name: .authorization) else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "dpop" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    /// Whether a program presents a token. Browsers never add one by themselves.
    var presentsToken: Bool {
        bearerAuthorization != nil || dpopAuthorization != nil
    }
}
