import Foundation
import StratoAgentTestSupport
import Testing

@testable import StratoAgentCore

@Suite("Sparse file digest")
struct SparseFileDigestTests {
    private let chunk = SparseFileDigest.chunkBytes

    /// Writes `pieces` into a file of `size` bytes and leaves the rest a hole.
    private func file(_ name: String, in dir: String, size: Int, pieces: [Int: Data]) throws -> String {
        let path = dir + "/" + name
        #expect(FileManager.default.createFile(atPath: path, contents: nil))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
        for (offset, data) in pieces {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
        }
        return path
    }

    @Test("a hole and written zeros give the same digest")
    func holesAreZeros() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let text = Data("data".utf8)
        let sparse = try file("a", in: dir, size: 5 * chunk + 100, pieces: [3 * chunk + 7: text])
        let zeros = try file(
            "b", in: dir, size: 5 * chunk + 100,
            pieces: [0: Data(count: 3 * chunk + 7) + text + Data(count: 2 * chunk + 89)])
        #expect(try SparseFileDigest.sha256Hex(ofFileAt: sparse) == SparseFileDigest.sha256Hex(ofFileAt: zeros))
    }

    @Test("size, place and content all count")
    func differences() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let text = Data("data".utf8)
        let digests = try [
            file("base", in: dir, size: 4 * chunk, pieces: [0: text]),
            file("longer", in: dir, size: 4 * chunk + 1, pieces: [0: text]),
            file("moved by a chunk", in: dir, size: 4 * chunk, pieces: [chunk: text]),
            file("moved by a byte", in: dir, size: 4 * chunk, pieces: [1: text]),
            file("other", in: dir, size: 4 * chunk, pieces: [0: Data("dat4".utf8)]),
            file("last byte", in: dir, size: 4 * chunk, pieces: [0: text, 4 * chunk - 1: Data([1])]),
            file("hole", in: dir, size: 4 * chunk, pieces: [:]),
            file("empty", in: dir, size: 0, pieces: [:]),
        ].map { try SparseFileDigest.sha256Hex(ofFileAt: $0) }
        #expect(Set(digests).count == digests.count)
    }
}
