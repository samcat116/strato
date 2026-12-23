import Crypto
import Foundation
import StratoAgentSPIFFE
import X509

/// A miniature SPIRE-shaped PKI in the agent's own SVID types: one CA, a
/// control-plane server SVID, a rogue workload SVID from the same trust
/// domain, an agent client SVID, and a foreign-CA certificate claiming the
/// control plane's SPIFFE ID.
public struct PinningTestPKI: Sendable {
    public let caPEM: String
    public let controlPlaneSVID: X509SVID
    public let rogueSVID: X509SVID
    public let agentSVID: X509SVID
    public let foreignControlPlaneSVID: X509SVID

    public init(agentTrustDomain: String = "strato.local") throws {
        let (ca, caKey, caName) = try Self.makeCA(commonName: "Test SPIRE CA")
        caPEM = try ca.serializeAsPEM().pemString

        let (foreignCA, foreignCAKey, foreignCAName) = try Self.makeCA(commonName: "Foreign CA")

        func makeSVID(
            commonName: String,
            spiffePath: String,
            trustDomain: String = "strato.local",
            issuerName: DistinguishedName,
            issuerKey: Certificate.PrivateKey,
            trustBundlePEM: [String]
        ) throws -> X509SVID {
            let key = P256.Signing.PrivateKey()
            let leaf = try Certificate(
                version: .v3,
                serialNumber: .init(),
                publicKey: Certificate.PrivateKey(key).publicKey,
                notValidBefore: Date().addingTimeInterval(-60),
                notValidAfter: Date().addingTimeInterval(3600),
                issuer: issuerName,
                subject: try DistinguishedName { CommonName(commonName) },
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    KeyUsage(digitalSignature: true)
                    SubjectAlternativeNames([
                        .uniformResourceIdentifier("spiffe://\(trustDomain)\(spiffePath)")
                    ])
                },
                issuerPrivateKey: issuerKey
            )
            return X509SVID(
                spiffeID: SPIFFEIdentity(trustDomain: trustDomain, path: spiffePath),
                certificateChain: [try leaf.serializeAsPEM().pemString],
                privateKey: key.pemRepresentation,
                trustBundle: trustBundlePEM,
                expiresAt: leaf.notValidAfter
            )
        }

        controlPlaneSVID = try makeSVID(
            commonName: "control-plane",
            spiffePath: "/control-plane",
            issuerName: caName,
            issuerKey: caKey,
            trustBundlePEM: [caPEM]
        )

        // A valid SVID from the same trust domain that is NOT the control
        // plane: chain verification alone would accept it as a server.
        rogueSVID = try makeSVID(
            commonName: "rogue-workload",
            spiffePath: "/agent/rogue",
            issuerName: caName,
            issuerKey: caKey,
            trustBundlePEM: [caPEM]
        )

        agentSVID = try makeSVID(
            commonName: "test-agent",
            spiffePath: "/agent/test-agent",
            trustDomain: agentTrustDomain,
            issuerName: caName,
            issuerKey: caKey,
            trustBundlePEM: [caPEM]
        )

        // Claims the control plane's SPIFFE ID but is signed by a different
        // CA. Its trust bundle is the REAL CA so the server side still
        // accepts the agent's client certificate — isolating the client-side
        // chain-walk failure.
        foreignControlPlaneSVID = try makeSVID(
            commonName: "foreign-control-plane",
            spiffePath: "/control-plane",
            issuerName: foreignCAName,
            issuerKey: foreignCAKey,
            trustBundlePEM: [caPEM]
        )
        _ = foreignCA
    }

    private static func makeCA(
        commonName: String
    ) throws -> (Certificate, Certificate.PrivateKey, DistinguishedName) {
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let name = try DistinguishedName {
            CommonName("\(commonName) \(UUID().uuidString.prefix(8))")
        }
        let ca = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: key.publicKey,
            notValidBefore: Date().addingTimeInterval(-3600),
            notValidAfter: Date().addingTimeInterval(86400),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
                Critical(KeyUsage(keyCertSign: true))
            },
            issuerPrivateKey: key
        )
        return (ca, key, name)
    }
}
