import Crypto
import Foundation

/// A secret key of Ceph's own authentication, cephx.
struct CephxKey {
    let text: String

    /// A new key for AES-128.
    ///
    /// Ceph has had keys for AES-256 since 20.2.4 (CVE-2025-30156), but the
    /// libraries that VMs' disks go through come from the hosts' distribution, and
    /// Ubuntu 26.04's can't read those. The weakness is in what is encrypted with
    /// such a key: it can be altered unnoticed. The worst of it, forging the tickets
    /// that daemons accept, doesn't apply, because Ceph's own keys here are for
    /// AES-256. What is left is a client's exchange with the monitors.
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
