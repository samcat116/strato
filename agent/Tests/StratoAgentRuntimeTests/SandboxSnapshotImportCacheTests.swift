#if os(Linux)
import Crypto
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime
@testable import SwiftFirecracker

@Suite("Snapshot import cache")
struct SandboxSnapshotImportCacheTests {
    private static let mebibyte = 1 << 20
    private static let budget = Int64(16 * mebibyte)

    @Test("an import evicts others for its disk's data, not for its size", arguments: [(1, true), (12, false)])
    func evictsForMeasuredData(dataMebibytes: Int, keepsOther: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        // An import from long ago that takes half of the budget.
        let other = root.path + "/snapshot-imports/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8 * Self.mebibyte).write(to: URL(fileURLWithPath: other + "/rootfs.ext4"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: other)

        // The new disk is four times the budget, mostly empty.
        let data = Data(repeating: 7, count: dataMebibytes * Self.mebibyte)
        let diskSize = 4 * Int(Self.budget)
        let small = Data("small".utf8)
        let runtime = try Self.makeRuntime(root: root) { url, path in
            let isDisk = url.path.hasSuffix(SandboxSnapshotArtifactKind.rootfs.protocolValue)
            try (isDisk ? data : small).write(to: URL(fileURLWithPath: path))
            if isDisk {
                let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                try file.truncate(atOffset: UInt64(diskSize))
                try file.close()
            }
        }
        let descriptors = SandboxSnapshotArtifactKind.knownCases.map { kind in
            let bytes = kind == .rootfs ? data + Data(count: diskSize - data.count) : small
            return SandboxSnapshotArtifactDescriptor(
                kind: kind, downloadURL: "/" + kind.protocolValue, sizeBytes: Int64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }

        let imported = try await runtime.stageSnapshotArchive(
            sourceSandboxId: UUID().uuidString, snapshotId: UUID().uuidString, artifacts: descriptors)

        #expect(FileManager.default.fileExists(atPath: imported + "/rootfs.ext4"))
        #expect(FileManager.default.fileExists(atPath: other) == keepsOther)
    }

    private static func makeRuntime(
        root: URL, download: @escaping SnapshotArtifactTransfer.FileDownloader
    ) throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "snapshot-import-test")
        let binary = root.path + "/missing-firecracker"
        let sockets = root.path + "/sockets"
        return try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(firecrackerBinaryPath: binary, socketDirectory: sockets, logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: root.path + "/images"),
            socketDirectory: sockets, sandboxStoragePath: root.path, guestImagePath: root.path + "/missing-kernel",
            firecrackerBinaryPath: binary,
            jailer: SandboxJailerConfig(
                jailerBinaryPath: root.path + "/missing-jailer", chrootBaseDir: root.path + "/jails", uidBase: 100000),
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: 100000), legacyJailerUIDBase: 100000,
            jailNewSandboxes: true, warmStartEnabled: false, warmCacheBudgetBytes: budget,
            snapshotTransfer: SnapshotArtifactTransfer(
                controlPlaneBaseURL: "http://control-plane.invalid", downloadFile: download,
                uploadFile: { _, _ in }))
    }
}
#endif
