import Foundation

/// Checks untrusted import metadata without opening any referenced files.
/// Local volume snapshots reuse the prefix check because they also must stand alone.
public enum ImportedDiskImageValidation {
    /// QEMU supports clusters up to 2 MiB. Header extensions live in the first
    /// cluster, so this bounds both streaming retention and parser work.
    public static let probeLength = 2 * 1024 * 1024
    private static let magic: [UInt8] = [0x51, 0x46, 0x49, 0xFB]

    public struct InvalidImage: LocalizedError, Sendable {
        public let reason: String
        public var errorDescription: String? { "Invalid imported disk image: \(reason)" }
    }

    /// What an imported file is, named as `qemu-img -f` names it.
    ///
    /// This is decided here, from the file's first bytes, and never by asking
    /// `qemu-img` to probe: its probe also recognizes formats that are nothing
    /// but a list of other files to read, such as a text VMDK descriptor, and
    /// a conversion then copies those host files into the tenant's disk
    /// (STR-481). A file that carries none of these signatures is raw, so its
    /// bytes are copied as they are and never interpreted.
    public enum Format: String, Sendable, CaseIterable {
        case raw, qcow2, vmdk, vpc, vhdx

        public init(prefix: [UInt8]) {
            self =
                Self.signatures.first { prefix.starts(with: $0.magic) }?.format ?? .raw
        }

        // A fixed VHD has `conectix` only in its last sector. It is raw data
        // plus that sector, and is imported as such.
        private static let signatures: [(magic: [UInt8], format: Format)] = [
            (Array("vhdxfile".utf8), .vhdx),
            (Array("conectix".utf8), .vpc),
            (ImportedDiskImageValidation.magic, .qcow2),
            (Array("KDMV".utf8), .vmdk),
        ]
    }

    public struct PreparedImage: Sendable {
        public let path: String
        public let format: Format
        private let directory: URL
        fileprivate init(path: String, format: Format, directory: URL) {
            self.path = path
            self.format = format
            self.directory = directory
        }
        /// Best-effort cleanup of import-only scratch bytes, including on failure.
        public func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    /// Cache publication can replace a filename between validation and use.
    /// Copy to private scratch first, then validate the exact immutable bytes
    /// that every probe, copy, and conversion will consume. Keeping the basename
    /// and file mode preserves self-contained formats and copy semantics.
    ///
    /// The scratch needs room for the whole image, which the system's temporary
    /// directory may not have: many distributions keep it in memory.
    public static func prepare(
        filePath: String, scratchDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> PreparedImage {
        let directory =
            scratchDirectory
            .appendingPathComponent("strato-image-import-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent((filePath as NSString).lastPathComponent)
        do {
            try FileManager.default.copyItem(atPath: filePath, toPath: destination.path)
            // A copied symlink would still reopen mutable bytes outside scratch.
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw InvalidImage(reason: "import source must be a regular file")
            }
            let prefix = try self.prefix(ofFileAt: destination.path)
            try validate(prefix: prefix)
            return PreparedImage(path: destination.path, format: Format(prefix: prefix), directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public static func validate(filePath: String) throws {
        try validate(prefix: prefix(ofFileAt: filePath))
    }

    private static func prefix(ofFileAt filePath: String) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }
        return Array(try handle.read(upToCount: probeLength) ?? Data())
    }

    /// A text VMDK descriptor begins with this line. It holds no disk data,
    /// only the names of the files that do.
    private static let vmdkDescriptor = Array("# Disk DescriptorFile".utf8)

    public static func validate(prefix: [UInt8]) throws {
        func require(_ condition: Bool, _ reason: String) throws {
            guard condition else { throw InvalidImage(reason: reason) }
        }
        try require(
            !prefix.starts(with: vmdkDescriptor),
            "a VMDK descriptor that keeps its data in other files cannot be imported; upload a single-file image")
        if Format(prefix: prefix) == .vmdk {
            // A sparse header with no capacity makes QEMU read the embedded
            // descriptor as a list of other files, like the text form above.
            // The capacity is the little-endian 64-bit field after the magic,
            // version and flags.
            try require(prefix.count >= 20, "truncated VMDK header")
            try require(prefix[12..<20].contains { $0 != 0 }, "a VMDK that keeps its data in other files")
        }
        guard prefix.starts(with: magic) else { return }
        func integer(_ offset: Int, _ count: Int) -> UInt64 {
            prefix[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        try require(prefix.count >= 72, "truncated header")
        let version = integer(4, 4)
        try require(version == 2 || version == 3, "unsupported version")
        // backing_file_size is undefined when backing_file_offset is zero.
        try require(integer(8, 8) == 0, "backing file references are not allowed")
        let clusterBits = integer(20, 4)
        try require((9...21).contains(clusterBits), "unsupported cluster size")
        let clusterSize = 1 << Int(clusterBits)
        var headerLength = 72
        if version == 3 {
            try require(prefix.count >= 104, "truncated version 3 header")
            let incompatible = integer(72, 8)
            try require(incompatible & (1 << 2) == 0, "external data files are not allowed")
            try require(incompatible & ~UInt64(0x1f) == 0, "unsupported incompatible features")
            try require(integer(88, 8) & (1 << 1) == 0, "external raw data files are not allowed")
            headerLength = Int(integer(100, 4))
            try require(headerLength >= 104 && headerLength % 8 == 0, "invalid header length")
        }
        try require(headerLength <= clusterSize, "header exceeds first cluster")
        try require(prefix.count >= clusterSize, "truncated first cluster")
        var offset = headerLength
        while offset < clusterSize {
            try require(clusterSize - offset >= 8, "truncated header extension")
            let type = integer(offset, 4)
            let length = integer(offset + 4, 4)
            if type == 0 { return }
            try require(type != 0x44415441, "external data file metadata is not allowed")
            let paddedLength = (length + 7) & ~UInt64(7)
            try require(paddedLength <= UInt64(clusterSize - offset - 8), "header extension exceeds first cluster")
            offset += 8 + Int(paddedLength)
        }
    }
}
