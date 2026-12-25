import Crypto
import Foundation

/// A secret key of Ceph's own authentication, cephx.
struct CephxKey {
    let text: String

    /// A new key for AES-128, because the Ceph libraries of the hosts' distribution
    /// can't read newer ones yet.
    init(at now: Date = Date()) {
        // Ceph's CryptoKey: type, time of creation and the length of the secret,
        // all little-endian, before the secret itself.
        let seconds = UInt32(now.timeIntervalSince1970)
        let secret = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        var data = Data()
        for field in [UInt16(1).littleEndian] { withUnsafeBytes(of: field) { data.append(contentsOf: $0) } }
        for field in [seconds.littleEndian, UInt32(0)] { withUnsafeBytes(of: field) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt16(secret.count).littleEndian) { data.append(contentsOf: $0) }
        text = (data + secret).base64EncodedString()
    }

    /// The key in a keyring with one identity.
    init?(keyring: String) {
        let line = keyring.split(whereSeparator: \.isNewline)
            .first { $0.wholeMatch(of: /\s*key\s*=\s*\S+\s*/) != nil }
        guard let value = line?.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        text = value
    }
}
