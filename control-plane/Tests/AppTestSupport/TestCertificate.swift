import Crypto
import Foundation
import X509

/// A certificate for a server, from an authority that exists only for it.
package struct TestCertificate {
    /// The server's own, then the authority's.
    package let chain: String
    package let authority: String
    package let privateKey: String

    /// - Parameter lifetime: In seconds from now. A negative one has passed.
    package init(for names: [String], lifetime: TimeInterval = 86400) throws {
        let start = Date().addingTimeInterval(-90 * 86400)
        let authorityKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let issuer = try DistinguishedName { CommonName("Test CA") }
        let authority = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: authorityKey.publicKey, notValidBefore: start,
            notValidAfter: Date().addingTimeInterval(86400 * 365), issuer: issuer, subject: issuer,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
                Critical(KeyUsage(keyCertSign: true))
            }, issuerPrivateKey: authorityKey)
        let key = P256.Signing.PrivateKey()
        let leaf = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: Certificate.PrivateKey(key).publicKey,
            notValidBefore: start, notValidAfter: Date().addingTimeInterval(lifetime), issuer: issuer,
            subject: try DistinguishedName { CommonName("server") }, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                if !names.isEmpty { SubjectAlternativeNames(names.map { .dnsName($0) }) }
            }, issuerPrivateKey: authorityKey)
        self.authority = try authority.serializeAsPEM().pemString
        chain = try leaf.serializeAsPEM().pemString + "\n" + self.authority
        privateKey = key.pemRepresentation
    }
}
