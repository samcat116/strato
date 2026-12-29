import Foundation
import SwiftASN1
import Vapor
import X509

/// The TLS certificate of an S3 gateway that Strato runs, with the ones between it
/// and its authority, and its private key.
struct GatewayCertificate {
    /// Written anew, so that nothing but certificates gets into the gateway's
    /// configuration, and each ends with a line break.
    let chain: String
    let privateKey: String
    private let leaf: Certificate

    init(chain text: String, privateKey keyText: String) throws {
        guard text.utf8.count <= 64 << 10, let documents = try? PEMDocument.parseMultiple(pemString: text),
            let certificates = try? documents.map({ try Certificate(pemDocument: $0) }), let leaf = certificates.first
        else {
            throw Abort(.badRequest, reason: "'certificate' must be PEM certificates, of at most 64 KiB altogether")
        }
        // A file may also have the parameters of the curve, before the key.
        guard keyText.utf8.count <= 16 << 10, let documents = try? PEMDocument.parseMultiple(pemString: keyText),
            let document = documents.first(where: { $0.discriminator.hasSuffix("PRIVATE KEY") }),
            let key = try? Certificate.PrivateKey(pemDocument: document)
        else {
            throw Abort(.badRequest, reason: "'privateKey' must be an RSA or EC key as PEM, without a passphrase")
        }
        guard key.publicKey == leaf.publicKey else {
            throw Abort(
                .badRequest,
                reason: "'privateKey' doesn't belong to the first certificate. The gateway's own must come before "
                    + "those of its authorities")
        }
        self.chain = try certificates.map { try $0.serializeAsPEM().pemString + "\n" }.joined()
        self.privateKey = document.pemString + "\n"
        self.leaf = leaf
    }

    func validate(for hostname: String, at now: Date) throws {
        guard leaf.notValidBefore <= now, leaf.notValidAfter > now else {
            throw Abort(
                .badRequest,
                reason: "'certificate' is valid from \(leaf.notValidBefore) to \(leaf.notValidAfter), and not now")
        }
        let names =
            ((try? leaf.extensions.subjectAlternativeNames) ?? nil)?.compactMap { name -> String? in
                guard case .dnsName(let text) = name else { return nil }
                return text.lowercased()
            } ?? []
        guard names.contains(where: { Self.covers($0, hostname) }) else {
            throw Abort(
                .badRequest,
                reason: "'certificate' isn't for \(hostname). "
                    + (names.isEmpty ? "It names no host" : "It is for \(names.joined(separator: ", "))"))
        }
    }

    /// A star stands for one label, the first one.
    static func covers(_ name: String, _ hostname: String) -> Bool {
        if name == hostname { return true }
        guard name.hasPrefix("*."), let dot = hostname.firstIndex(of: ".") else { return false }
        return hostname[dot...] == name.dropFirst()
    }

    static func expiry(ofChain text: String) -> Date? {
        guard let document = try? PEMDocument.parseMultiple(pemString: text).first else { return nil }
        return try? Certificate(pemDocument: document).notValidAfter
    }
}
