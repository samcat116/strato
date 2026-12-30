import Foundation

enum TarArchive {
    private static let blockSize = 512

    /// Whether every entry of the archive in `file` is there, and the two empty
    /// blocks after the last one. `tar` doesn't ask for those, so it takes an
    /// archive that was cut off between two entries for a complete one.
    ///
    /// This follows the entries, because the last blocks of a file can be empty
    /// as well.
    static func isComplete(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset: UInt64 = 0
        while true {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: blockSize), header.count == blockSize else { return false }
            if header.allSatisfy({ $0 == 0 }) {
                guard let last = try handle.read(upToCount: blockSize) else { return false }
                return last.count == blockSize && last.allSatisfy { $0 == 0 }
            }
            guard let size = size(inHeader: [UInt8](header)) else { return false }
            let blocks = size / UInt64(blockSize) + (size % UInt64(blockSize) == 0 ? 0 : 1)
            // Far more than any transfer has, and small enough not to overflow.
            guard blocks < 1 << 40 else { return false }
            offset += UInt64(blockSize) * (1 + blocks)
        }
    }

    /// Bytes of the entry's contents: octal digits, or a binary number after a
    /// set top bit if there are too many for that.
    private static func size(inHeader header: [UInt8]) -> UInt64? {
        let field = header[124..<136]
        if field.first == 0x80 {
            guard field.dropFirst().dropLast(8).allSatisfy({ $0 == 0 }) else { return nil }
            return field.suffix(8).reduce(0) { $0 << 8 | UInt64($1) }
        }
        let text = String(decoding: field, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        return text.isEmpty ? 0 : UInt64(text, radix: 8)
    }
}
