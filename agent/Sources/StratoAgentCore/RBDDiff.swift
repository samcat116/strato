import Foundation

#if canImport(Glibc)
import Glibc

// Glibc's module leaves them out.
private let SEEK_DATA: Int32 = 3
private let SEEK_HOLE: Int32 = 4
#else
import Darwin
#endif

/// The stream that `rbd export-diff` writes and `rbd import-diff` reads,
/// version 1 ("rbd diff v1").
///
/// It is a header, metadata records and data records, closed by an end record.
/// A data record holds one range, either its bytes or "this is zero now". Every
/// integer is little-endian.
///
/// Strato stores an exported snapshot as several files, each a complete diff on
/// its own. The files can then be sent, checked and applied one at a time,
/// without a second copy of the volume on either host. They leave out the
/// snapshot names, because `rbd import-diff` would look for those in the volume.
enum RBDDiff {
    static let header = Data("rbd diff v1\n".utf8)

    enum Tag {
        static let fromSnapshot = UInt8(ascii: "f")
        static let toSnapshot = UInt8(ascii: "t")
        static let size = UInt8(ascii: "s")
        static let data = UInt8(ascii: "w")
        static let zero = UInt8(ascii: "z")
        static let end = UInt8(ascii: "e")
    }

    /// `rbd import-diff` holds a whole data record in memory.
    static let maximumRecordBytes = 4 << 20

    enum FormatError: Error, LocalizedError, ClassifiableError {
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case .malformed(let reason): return "malformed RBD diff: \(reason)"
            }
        }

        var failureClassification: FailureClassification { .permanent }
    }

    static func bytes(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}

/// Writes one snapshot as a series of complete diff files, and hands each of
/// them over as soon as it is full.
final class RBDDiffPartWriter {
    typealias Deliver = (_ path: String, _ number: Int) async throws -> Void

    private let directory: String
    private let partBytes: Int
    private let deliver: Deliver
    private var volumeSize: UInt64?
    private var file: FileHandle?
    private var written = 0
    private(set) var partCount = 0

    /// - Parameter partBytes: a file is closed at the first record that takes it
    ///   to this size.
    init(directory: String, partBytes: Int, deliver: @escaping Deliver) {
        self.directory = directory
        self.partBytes = partBytes
        self.deliver = deliver
    }

    private var path: String { "\(directory)/part" }

    func setVolumeSize(_ size: UInt64) { volumeSize = size }

    func write(_ data: Data, at offset: UInt64) async throws {
        guard !data.isEmpty else { return }
        try append(Data([RBDDiff.Tag.data]) + RBDDiff.bytes(offset) + RBDDiff.bytes(UInt64(data.count)))
        try append(data)
        if written >= partBytes { try await closePart() }
    }

    func zero(at offset: UInt64, count: UInt64) async throws {
        guard count > 0 else { return }
        try append(Data([RBDDiff.Tag.zero]) + RBDDiff.bytes(offset) + RBDDiff.bytes(count))
        if written >= partBytes { try await closePart() }
    }

    /// Hands over the last file. A snapshot without data still has one, which
    /// carries the volume's size.
    func finish() async throws {
        if file == nil, partCount == 0 { try append(Data()) }
        try await closePart()
    }

    /// Removes a file that was not handed over.
    func discard() {
        try? file?.close()
        file = nil
        unlink(path)
    }

    private func append(_ data: Data) throws {
        if file == nil {
            guard let volumeSize else { throw RBDDiff.FormatError.malformed("the volume's size is missing") }
            unlink(path)
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let opened = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            file = opened
            try opened.write(contentsOf: RBDDiff.header + Data([RBDDiff.Tag.size]) + RBDDiff.bytes(volumeSize))
            written = 0
        }
        try file?.write(contentsOf: data)
        written += data.count
    }

    private func closePart() async throws {
        guard let open = file else { return }
        try open.write(contentsOf: Data([RBDDiff.Tag.end]))
        try open.close()
        file = nil
        defer { unlink(path) }
        try await deliver(path, partCount)
        partCount += 1
    }
}

/// Reads a diff in whatever pieces it arrives, and passes its records on.
///
/// A data record may be longer than memory allows, so its bytes come out in
/// pieces of at most `RBDDiff.maximumRecordBytes`.
struct RBDDiffReader {
    enum Record: Equatable {
        case size(UInt64)
        case data(offset: UInt64, bytes: Data)
        case zero(offset: UInt64, count: UInt64)
        case end
    }

    private var buffer = Data()
    private var sawHeader = false
    private var ended = false
    /// The rest of the data record that is being read.
    private var pending: (offset: UInt64, count: UInt64)?

    var isComplete: Bool { ended && buffer.isEmpty }

    /// Works best with pieces of about `RBDDiff.maximumRecordBytes`: each call
    /// copies what the last one left over.
    mutating func append(_ data: Data) { buffer = Data(buffer) + data }

    /// The next record, or nil when more input is needed.
    mutating func next() throws -> Record? {
        if !sawHeader {
            guard let header = take(RBDDiff.header.count) else { return nil }
            guard header == RBDDiff.header else { throw RBDDiff.FormatError.malformed("unknown header") }
            sawHeader = true
        }
        while true {
            if let current = pending {
                let wanted = Int(min(current.count, UInt64(RBDDiff.maximumRecordBytes)))
                guard let bytes = take(wanted) else { return nil }
                let left = current.count - UInt64(wanted)
                pending = left == 0 ? nil : (current.offset + UInt64(wanted), left)
                return .data(offset: current.offset, bytes: bytes)
            }
            if ended {
                guard buffer.isEmpty else { throw RBDDiff.FormatError.malformed("data after the end") }
                return nil
            }
            guard let tag = buffer.first else { return nil }
            switch tag {
            case RBDDiff.Tag.fromSnapshot, RBDDiff.Tag.toSnapshot:
                guard let length = peekInteger(at: 1, as: UInt32.self) else { return nil }
                guard length <= 4096 else { throw RBDDiff.FormatError.malformed("snapshot name too long") }
                guard take(5 + Int(length)) != nil else { return nil }
            case RBDDiff.Tag.size:
                guard let size = peekInteger(at: 1, as: UInt64.self) else { return nil }
                _ = take(9)
                return .size(size)
            case RBDDiff.Tag.data, RBDDiff.Tag.zero:
                guard let offset = peekInteger(at: 1, as: UInt64.self),
                    let count = peekInteger(at: 9, as: UInt64.self)
                else { return nil }
                guard !offset.addingReportingOverflow(count).overflow else {
                    throw RBDDiff.FormatError.malformed("range out of bounds")
                }
                _ = take(17)
                if tag == RBDDiff.Tag.zero { return .zero(offset: offset, count: count) }
                if count > 0 { pending = (offset, count) }
            case RBDDiff.Tag.end:
                _ = take(1)
                ended = true
                return .end
            default:
                throw RBDDiff.FormatError.malformed("unknown record \(tag)")
            }
        }
    }

    private mutating func take(_ count: Int) -> Data? {
        guard buffer.count >= count else { return nil }
        let taken = Data(buffer.prefix(count))
        buffer = buffer.dropFirst(count)
        return taken
    }

    private func peekInteger<T: FixedWidthInteger>(at position: Int, as _: T.Type) -> T? {
        let size = MemoryLayout<T>.size
        guard buffer.count >= position + size else { return nil }
        return buffer.dropFirst(position).prefix(size).withUnsafeBytes {
            T(littleEndian: $0.loadUnaligned(as: T.self))
        }
    }
}

/// Applies diff files to a raw disk image on a filesystem, for volumes outside
/// Ceph.
enum RBDDiffFile {
    static func apply(_ path: String, to rawImage: String, maximumSize: UInt64) throws {
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? input.close() }
        let output = open(rawImage, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw failure() }
        defer { close(output) }

        var reader = RBDDiffReader()
        var size: UInt64?
        func requireRange(_ offset: UInt64, _ count: UInt64) throws {
            guard let size, offset <= size, count <= size - offset else {
                throw RBDDiff.FormatError.malformed("range beyond the volume's end")
            }
        }
        while true {
            while let record = try reader.next() {
                switch record {
                case .size(let newSize):
                    guard newSize <= maximumSize else {
                        throw RBDDiff.FormatError.malformed("the volume is larger than expected")
                    }
                    guard ftruncate(output, off_t(newSize)) == 0 else { throw failure() }
                    size = newSize
                case .data(let offset, let bytes):
                    try requireRange(offset, UInt64(bytes.count))
                    try write(bytes, to: output, at: offset)
                case .zero(let offset, let count):
                    try requireRange(offset, count)
                    try zero(output, at: offset, count: count)
                case .end:
                    break
                }
            }
            guard let chunk = try input.read(upToCount: RBDDiff.maximumRecordBytes), !chunk.isEmpty else { break }
            reader.append(chunk)
        }
        guard reader.isComplete else { throw RBDDiff.FormatError.malformed("the end is missing") }
        guard fsync(output) == 0 else { throw failure() }
    }

    /// Writes the parts of a sparse raw image that hold data.
    static func write(_ rawImage: String, to writer: RBDDiffPartWriter) async throws {
        let input = open(rawImage, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw failure() }
        defer { close(input) }
        let size = lseek(input, 0, SEEK_END)
        guard size >= 0 else { throw failure() }
        writer.setVolumeSize(UInt64(size))

        var position: off_t = 0
        while let (start, end) = try nextData(in: input, from: position) {
            position = start
            while position < end {
                try Task.checkCancellation()
                let wanted = Int(min(end - position, off_t(RBDDiff.maximumRecordBytes)))
                let bytes = try read(wanted, from: input, at: position)
                try await writer.write(bytes, at: UInt64(position))
                position += off_t(bytes.count)
            }
        }
        try await writer.finish()
    }

    private static func read(_ count: Int, from file: Int32, at offset: off_t) throws -> Data {
        var data = Data(count: count)
        let received = data.withUnsafeMutableBytes { buffer -> Int in
            while true {
                let result = pread(file, buffer.baseAddress, count, offset)
                if result < 0, errno == EINTR { continue }
                return result
            }
        }
        guard received > 0 else { throw failure() }
        return received == count ? data : Data(data.prefix(received))
    }

    private static func write(_ data: Data, to file: Int32, at offset: UInt64) throws {
        try data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let result = pwrite(
                    file, buffer.baseAddress?.advanced(by: done), buffer.count - done, off_t(offset) + off_t(done))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw failure()
                }
                done += result
            }
        }
    }

    /// Overwrites only what holds data, so that holes stay holes.
    private static func zero(_ file: Int32, at offset: UInt64, count: UInt64) throws {
        let limit = off_t(offset + count)
        var position = off_t(offset)
        while position < limit, let (start, end) = try nextData(in: file, from: position), start < limit {
            position = start
            let stop = min(end, limit)
            while position < stop {
                let length = min(stop - position, off_t(RBDDiff.maximumRecordBytes))
                try write(Data(count: Int(length)), to: file, at: UInt64(position))
                position += length
            }
        }
    }

    /// The next stretch without holes at or after `position`.
    private static func nextData(in file: Int32, from position: off_t) throws -> (start: off_t, end: off_t)? {
        let start = lseek(file, position, SEEK_DATA)
        if start < 0 {
            if errno == ENXIO { return nil }
            throw failure()
        }
        let end = lseek(file, start, SEEK_HOLE)
        guard end > start else { throw failure() }
        return (start, end)
    }

    private static func failure() -> POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }
}
