import NIOCore
import NIOHTTP1

/// The start line and headers of an HTTP/1 message.
///
/// The preview listener reads and rewrites these and passes everything after
/// them on as it came, so bodies, trailers, upgrades and streamed responses
/// need no handling of their own.
struct HTTPMessageHead: Equatable, Sendable {
    /// Bytes are kept as Latin-1 scalars, so what is not rewritten goes out the
    /// way it came in.
    var startLine: String
    var headers: HTTPHeaders

    static let maxBytes = 64 * 1024

    enum ParseError: Error { case tooLarge, malformed }

    /// Takes a head off the front of `buffer`, or returns `nil` when more bytes
    /// are needed.
    static func read(from buffer: inout ByteBuffer) throws -> HTTPMessageHead? {
        let view = buffer.readableBytesView
        guard let length = headLength(in: view) else {
            guard view.count < maxBytes else { throw ParseError.tooLarge }
            return nil
        }
        guard length <= maxBytes else { throw ParseError.tooLarge }
        // Every line, including the empty one that ends the head, ends in CRLF.
        var lines = view.prefix(length - 4).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        for index in lines.indices.dropLast() {
            guard lines[index].last == UInt8(ascii: "\r") else { throw ParseError.malformed }
            lines[index].removeLast()
        }
        guard !lines.contains(where: { $0.contains { $0 == 0 || $0 == UInt8(ascii: "\r") } }) else {
            throw ParseError.malformed
        }

        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else { throw ParseError.malformed }
            let name = line[..<colon]
            guard !name.isEmpty, name.allSatisfy(isTokenByte) else { throw ParseError.malformed }
            let value = line[line.index(after: colon)...]
                .drop(while: isBlank).reversed().drop(while: isBlank).reversed()
            headers.add(name: latin1(name), value: latin1(value))
        }
        let head = HTTPMessageHead(startLine: latin1(lines[0]), headers: headers)
        buffer.moveReaderIndex(forwardBy: length)
        return head
    }

    var serialized: ByteBuffer {
        var text = startLine + "\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "\r\n"
        return ByteBuffer(bytes: text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
    }

    private static func headLength(in bytes: ByteBufferView) -> Int? {
        var index = bytes.startIndex
        while let newline = bytes[index...].firstIndex(of: UInt8(ascii: "\n")) {
            if newline - bytes.startIndex >= 3, bytes[newline - 3..<newline].elementsEqual("\r\n\r".utf8) {
                return newline + 1 - bytes.startIndex
            }
            index = newline + 1
        }
        return nil
    }

    private static func latin1(_ bytes: some Sequence<UInt8>) -> String {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: bytes.lazy.map { Unicode.Scalar($0) })
        return String(text)
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}
