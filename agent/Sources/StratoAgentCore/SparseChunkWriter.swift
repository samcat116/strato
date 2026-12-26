import NIOCore
import NIOFileSystem

/// Writes a stream to a new file and leaves out the parts that are all zero.
///
/// The network carries a sparse file's holes as zeros. Written out, a mostly
/// empty sandbox disk would need its full size on this host, if only until it
/// was made sparse again.
struct SparseChunkWriter {
    static let chunkBytes = 64 * 1024

    private let handle: WriteFileHandle
    private var pending = ByteBuffer()
    private var offset: Int64 = 0

    init(_ handle: WriteFileHandle) {
        self.handle = handle
        pending.reserveCapacity(Self.chunkBytes)
    }

    mutating func write(_ bytes: ByteBuffer) async throws {
        var bytes = bytes
        while bytes.readableBytes > 0 {
            var part = bytes.readSlice(length: min(bytes.readableBytes, Self.chunkBytes - pending.readableBytes))!
            pending.writeBuffer(&part)
            if pending.readableBytes == Self.chunkBytes { try await flush() }
        }
    }

    /// Must follow the last write: it gives the file its full size.
    mutating func finish() async throws {
        try await flush()
        try await handle.resize(to: .bytes(offset))
    }

    private mutating func flush() async throws {
        if !pending.withUnsafeReadableBytes(SparseFileDigest.isZero) {
            try await handle.write(contentsOf: pending, toAbsoluteOffset: offset)
        }
        offset += Int64(pending.readableBytes)
        pending.clear(minimumCapacity: Self.chunkBytes)
    }
}
