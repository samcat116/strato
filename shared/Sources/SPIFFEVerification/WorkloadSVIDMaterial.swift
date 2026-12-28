import Foundation
import SPIFFEKit
import X509

/// One Workload API SVID converted to the PEM representation used by both clients.
/// Each client selects its identity and decides which bundles it requires.
public struct WorkloadSVIDMaterial: Sendable {
    public let certificateChain: [String]
    public let privateKey: String
    public let trustBundle: [String]
    public let expiresAt: Date

    public init(_ svid: Workload_X509SVID) throws(SPIFFEDecodingError) {
        let chain = try SPIFFEPEM.splitConcatenatedDER(Array(svid.x509Svid))
        guard let leaf = chain.first else {
            throw SPIFFEDecodingError("SVID response contains no certificates")
        }
        // Rotation and refresh both follow the leaf's lifetime.
        do {
            expiresAt = try Certificate(derEncoded: leaf).notValidAfter
        } catch {
            throw SPIFFEDecodingError("Failed to parse SVID leaf certificate: \(error)")
        }
        certificateChain = chain.map { SPIFFEPEM.certificate(Data($0)) }
        privateKey = SPIFFEPEM.privateKey(svid.x509SvidKey)
        trustBundle = try SPIFFEPEM.certificates(concatenatedDER: svid.bundle)
    }
}
