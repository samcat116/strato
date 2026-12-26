import Foundation

/// A two-way byte stream to something inside a guest, such as a server on one
/// of its ports. One task may read and one may write at a time.
public protocol GuestByteStream: Sendable {
    /// The next bytes, or `nil` once the far end has said it is done. Throws if
    /// the stream was cut off before that.
    func read() async throws -> Data?
    func write(_ data: Data) async throws
    /// Tells the far end that nothing more will be written. Reading goes on.
    func endWriting() async throws
    /// Ends both directions at once and releases a waiting read. Idempotent.
    func close() async
}

/// The host side of `sandbox-guest/init/src/stream_framing.rs`: how a byte
/// stream and its end are carried on a vsock connection.
///
/// Firecracker does not carry a half-closed connection across vsock, so each
/// direction is a series of chunks, a big-endian `UInt32` length and that many
/// bytes, and a length of zero ends the direction. The guest also sends the
/// length `UInt32.max`, without bytes, to find out whether the host is still
/// there; it can come after the end too.
public enum GuestStreamChunk {
    public static let end = Data(count: 4)
    static let probe = UInt32.max

    /// `bytes` as one chunk. Empty bytes are no chunk at all, because a chunk
    /// of length zero is the end.
    public static func encode(_ bytes: Data) -> Data {
        guard !bytes.isEmpty else { return Data() }
        let length = UInt32(bytes.count)
        var chunk = Data(capacity: 4 + bytes.count)
        for shift in [24, 16, 8, 0] { chunk.append(UInt8(truncatingIfNeeded: length >> UInt32(shift))) }
        chunk.append(bytes)
        return chunk
    }

    /// Takes the framing off again. The guest's bytes are untrusted: nothing is
    /// held back or reserved because of a length it claims.
    public struct Decoder: Sendable {
        private var header: UInt32 = 0
        private var headerBytes = 0
        private var remaining = 0
        /// The far end said it was done. Whatever follows is ignored.
        public private(set) var ended = false

        public init() {}

        /// The stream's bytes in `input`, which may start and stop anywhere.
        public mutating func decode(_ input: Data) -> Data {
            var rest = input[...]
            var output = Data()
            while !rest.isEmpty, !ended {
                if remaining > 0 {
                    let part = rest.prefix(remaining)
                    output.append(part)
                    remaining -= part.count
                    rest = rest.dropFirst(part.count)
                    continue
                }
                header = header << 8 | UInt32(rest.removeFirst())
                headerBytes += 1
                if headerBytes == 4 {
                    remaining = header == GuestStreamChunk.probe ? 0 : Int(header)
                    ended = header == 0
                    header = 0
                    headerBytes = 0
                }
            }
            return output
        }
    }
}
