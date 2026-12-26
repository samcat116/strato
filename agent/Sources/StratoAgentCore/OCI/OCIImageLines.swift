import Foundation

/// Reads a text file from an image line by line.
///
/// An image decides how large its files are, but not how much memory the agent
/// uses for them, so only one line is held at a time, and only the first
/// ``maxLineBytes`` of it.
final class OCIImageLines {
    static let maxLineBytes = 1024 * 1024
    private static let chunkBytes = 64 * 1024

    private let handle: FileHandle?
    private var chunk = Data()[...]

    /// - Parameter path: The file on the host, nil for a file that the image
    ///   doesn't have, which reads as an empty one.
    init(path: String?) throws {
        handle = try path.map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) }
    }

    deinit { try? handle?.close() }

    /// The next line without its line break, nil at the end of the file.
    func next() throws -> String? {
        var line = Data()
        var foundLine = false
        while true {
            if chunk.isEmpty {
                guard let read = try handle?.read(upToCount: Self.chunkBytes), !read.isEmpty else {
                    return foundLine ? String(decoding: line, as: UTF8.self) : nil
                }
                chunk = read[...]
            }
            foundLine = true
            let end = chunk.firstIndex(of: UInt8(ascii: "\n"))
            line.append(chunk[..<(end ?? chunk.endIndex)].prefix(Self.maxLineBytes - line.count))
            guard let end else {
                chunk = Data()[...]
                continue
            }
            chunk = chunk[(end + 1)...]
            return String(decoding: line, as: UTF8.self)
        }
    }
}
