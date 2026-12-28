import Foundation
import JWT
import StratoShared
import Vapor

/// Chrome 159 sends a public JWK only at registration. A refresh must use
/// exactly the registered verifier, regardless of what its header supplies.
struct DeviceSessionProof: JWTPayload {
    let jti: String

    func verify(using algorithm: some JWTAlgorithm) async throws {
        // The caller checks the signed identifier against the session's single-use challenge.
    }

    private struct Header: Decodable {
        let typ: String
        let alg: String
        let jwk: [String: String]?
        let crit: [String]?
    }

    struct PublicKey: Codable {
        let algorithm: String
        let parameters: [String: String]

        func verifier() throws -> JWK {
            let key = parameters
            guard key["alg"] == nil || key["alg"] == algorithm,
                key["use"] == nil || key["use"] == "sig",
                key["d"] == nil
            else { throw Abort(.unauthorized) }

            switch (algorithm, key["kty"]) {
            case ("ES256", "EC"):
                guard key["crv"] == "P-256", let x = key["x"], let y = key["y"],
                    Base64URL.decode(x)?.count == 32, Base64URL.decode(y)?.count == 32
                else { throw Abort(.unauthorized) }
                return .ecdsa(.es256, identifier: "device", x: x, y: y, curve: .p256)
            case ("RS256", "RSA"):
                guard let n = key["n"], let e = key["e"],
                    let modulus = Base64URL.decode(n), (256...512).contains(modulus.count),
                    e == "AQAB"
                else { throw Abort(.unauthorized) }
                return .rsa(.rs256, identifier: "device", modulus: n, exponent: e)
            default:
                throw Abort(.unauthorized)
            }
        }
    }

    static func verify(_ token: String, challenge: String, registered: PublicKey?) async throws -> PublicKey {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, token.utf8.count <= 8192,
            let bytes = Base64URL.decode(String(parts[0])),
            let header = try? JSONDecoder().decode(Header.self, from: bytes),
            header.typ == "dbsc+jwt", header.crit == nil
        else { throw Abort(.unauthorized) }

        let key: PublicKey
        if let registered {
            guard header.jwk == nil, header.alg == registered.algorithm else { throw Abort(.unauthorized) }
            key = registered
        } else {
            guard let jwk = header.jwk else { throw Abort(.unauthorized) }
            key = PublicKey(algorithm: header.alg, parameters: jwk)
        }

        let keys = JWTKeyCollection()
        do {
            try await keys.add(jwk: key.verifier())
            let claims = try await keys.verify(token, as: Self.self)
            guard claims.jti == challenge else { throw Abort(.unauthorized) }
        } catch {
            throw Abort(.unauthorized)
        }
        return key
    }
}
