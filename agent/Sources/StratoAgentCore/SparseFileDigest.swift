import Crypto
import Foundation

#if os(Linux)
import Glibc

// Glibc's module doesn't have this one.
private let SEEK_DATA: Int32 = 3
#else
import Darwin
#endif

/// SHA-256 over a file's data and where it lies, without reading its holes.
///
/// A sandbox's disk may be 10 GiB with only a few hundred MiB in it, and a
/// plain digest would read zeros for seconds, at times while the guest is
/// paused. Chunks that are all zero count as holes whether or not the file has
/// them allocated, so a copy with other holes has the same digest. It is not
/// the file's plain SHA-256 and can't be compared with one.
enum SparseFileDigest {
    static let chunkBytes = 1024 * 1024

    enum DigestError: Error, Equatable {
        case io(Int32)
        case truncated
    }

    static func sha256Hex(ofFileAt path: String) throws -> String {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw DigestError.io(errno) }
        defer { _ = close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw DigestError.io(errno) }
        return try sha256Hex(descriptor: fd, sizeBytes: Int64(metadata.st_size))
    }

    static func sha256Hex(descriptor fd: Int32, sizeBytes: Int64) throws -> String {
        var hasher = SHA256()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkBytes, alignment: 4096)
        defer { buffer.deallocate() }

        var offset: Int64 = 0
        while offset < sizeBytes, let data = try nextData(fd, from: offset), data < sizeBytes {
            let start = data / Int64(chunkBytes) * Int64(chunkBytes)
            let count = Int(min(Int64(chunkBytes), sizeBytes - start))
            let chunk = UnsafeMutableRawBufferPointer(rebasing: buffer[..<count])
            try readFully(fd, into: chunk, at: start)
            if !isZero(UnsafeRawBufferPointer(chunk)) {
                withUnsafeBytes(of: start.littleEndian) { hasher.update(bufferPointer: $0) }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(chunk))
            }
            offset = start + Int64(count)
        }
        withUnsafeBytes(of: sizeBytes.littleEndian) { hasher.update(bufferPointer: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Where the next allocated bytes start, or nil when only a hole is left.
    /// A filesystem that can't say is read as if it had no holes.
    private static func nextData(_ fd: Int32, from offset: Int64) throws -> Int64? {
        let found = lseek(fd, off_t(offset), SEEK_DATA)
        if found >= 0 { return Int64(found) }
        switch errno {
        case ENXIO: return nil
        case EINVAL, ENOTSUP, EOPNOTSUPP: return offset
        default: throw DigestError.io(errno)
        }
    }

    private static func readFully(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer, at start: Int64) throws {
        var done = 0
        while done < buffer.count {
            let count = pread(
                fd, buffer.baseAddress!.advanced(by: done), buffer.count - done, off_t(start) + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw DigestError.io(errno) }
            guard count > 0 else { throw DigestError.truncated }
            done += count
        }
    }

    static func isZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        // An empty buffer can still have an address.
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return true }
        guard bytes[0] == 0 else { return false }
        return memcmp(base, base.advanced(by: 1), bytes.count - 1) == 0
    }
}
