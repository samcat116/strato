import Foundation
import NIOConcurrencyHelpers

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Remembers which files matched their checksum, so that a cache reads each one
/// in full once per agent run instead of on every use.
///
/// A file that was written, replaced, or had its attributes changed since is
/// read again: the kernel updates its change time then, and no program can set
/// that back. What goes unnoticed until the agent restarts is damage that never
/// went through the filesystem, such as a failing disk.
final class VerifiedFiles: Sendable {
    /// How old a change time must be before a proof is kept, in seconds. Some
    /// filesystems only store whole or even seconds, so two writes this close
    /// together can leave the same time.
    static let settlingTime: TimeInterval = 2

    private struct Identity: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            #if canImport(Darwin)
            let changed = info.st_ctimespec
            #else
            let changed = info.st_ctim
            #endif
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            changedSeconds = Int64(changed.tv_sec)
            changedNanoseconds = Int64(changed.tv_nsec)
        }

        /// Whether another write would leave a different change time behind.
        var isSettled: Bool {
            let changed = Double(changedSeconds) + Double(changedNanoseconds) / 1e9
            return Date().timeIntervalSince1970 - changed > VerifiedFiles.settlingTime
        }
    }

    private struct Proof: Equatable {
        let identity: Identity
        let sha256: String
    }

    private let proofs = NIOLockedValueBox<[String: Proof]>([:])

    /// Whether the file's checksum is `sha256`, calling `hash` only when that
    /// isn't known yet.
    func verify(_ path: String, sha256: String, hash: (String) throws -> String) -> Bool {
        // Taken before reading, so a change during the read is noticed next time.
        let proof = Identity(path: path).map { (value: Proof(identity: $0, sha256: sha256), settled: $0.isSettled) }
        if let proof, proofs.withLockedValue({ $0[path] }) == proof.value { return true }

        guard (try? hash(path)) == sha256 else { return false }
        if let proof, proof.settled {
            // Evicted entries never come back under the same identity.
            let evicted = proofs.withLockedValue({ Array($0.keys) })
                .filter { !FileManager.default.fileExists(atPath: $0) }
            proofs.withLockedValue { proofs in
                for path in evicted { proofs[path] = nil }
                proofs[path] = proof.value
            }
        }
        return true
    }
}
