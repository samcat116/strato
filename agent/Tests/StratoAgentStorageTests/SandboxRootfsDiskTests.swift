import Foundation
import Logging
import StratoAgentTestSupport
import Testing

@testable import StratoAgentCore

@Suite("Sandbox root disk")
struct SandboxRootfsDiskTests {
    private static let mebibyte: Int64 = 1024 * 1024
    private static let toolsInstalled = ["mkfs.ext4", "resize2fs", "dumpe2fs", "e2fsck"].allSatisfy {
        FileManager.default.isExecutableFile(atPath: "/usr/sbin/" + $0)
    }

    private func makeFile(in dir: String, bytes: Int64) throws -> String {
        let path = dir + "/rootfs.ext4"
        #expect(FileManager.default.createFile(atPath: path, contents: nil))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return path
    }

    private func size(_ path: String) throws -> Int64 {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber).int64Value
    }

    private func run(_ tool: String, _ arguments: [String]) async throws -> ProcessResult {
        try await SubprocessBudget.run(URL(fileURLWithPath: "/usr/sbin/" + tool), arguments, .imageWork(bytes: 0))
    }

    @Test("an image that is large enough stays as it is", arguments: [nil, 0, 1, 64 * Self.mebibyte])
    func neverShrinks(diskBytes: Int64?) async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try makeFile(in: dir, bytes: 64 * Self.mebibyte)
        let disk = SandboxRootfsDisk(
            resizePath: "/bin/ls", logger: Logger(label: "test"),
            runSubprocess: { _, _, _ in
                Issue.record("must not resize")
                return ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
            })
        try await disk.grow(imageAt: path, to: diskBytes)
        #expect(try size(path) == 64 * Self.mebibyte)
    }

    @Test("a missing or failing resize2fs is reported")
    func failures() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try makeFile(in: dir, bytes: Self.mebibyte)
        let logger = Logger(label: "test")

        await #expect(throws: OCIError.self) {
            try await SandboxRootfsDisk(resizePath: dir + "/none", logger: logger)
                .grow(imageAt: path, to: 2 * Self.mebibyte)
        }
        #expect(try size(path) == Self.mebibyte)

        let failing = SandboxRootfsDisk(
            resizePath: "/bin/ls", logger: logger,
            runSubprocess: { _, _, _ in
                ProcessResult(
                    terminationStatus: 1, standardOutput: Data(), standardError: Data("bad magic number".utf8))
            })
        do {
            try await failing.grow(imageAt: path, to: 2 * Self.mebibyte)
            Issue.record("expected a failure")
        } catch let error as OCIError {
            #expect(error.localizedDescription.contains("bad magic number"))
        }
    }

    @Test("a small image grows to 10 GiB and stays sparse", .enabled(if: Self.toolsInstalled))
    func realImage() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/tree", withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: URL(fileURLWithPath: dir + "/tree/file"))
        let path = dir + "/rootfs.ext4"
        let logger = Logger(label: "test")
        try await Ext4ImageBuilder(logger: logger).buildImage(fromTree: dir + "/tree", at: path)

        try await SandboxRootfsDisk(logger: logger).grow(imageAt: path, to: 10 * 1024 * Self.mebibyte - 1)

        #expect(try size(path) == 10 * 1024 * Self.mebibyte)
        #expect(try #require(SnapshotFootprint.allocatedBytes(at: path)) < 64 * Self.mebibyte)
        #expect(try await run("e2fsck", ["-fn", path]).terminationStatus == 0)
        let header = try await run("dumpe2fs", ["-h", path]).combinedOutput
        let free = try #require(
            header.split(separator: "\n").first { $0.hasPrefix("Free blocks:") }?
                .split(separator: " ").last.flatMap { Int64($0) })
        // Metadata and the journal take less than 3% of the disk.
        #expect(free * 4096 > 10 * 1024 * Self.mebibyte * 97 / 100)
    }
}
