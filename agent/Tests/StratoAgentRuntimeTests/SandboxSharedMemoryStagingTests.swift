#if os(Linux)
import Foundation
import Glibc
import Logging
import StratoAgentCore
import StratoShared
import SwiftFirecracker
import Testing

@testable import StratoAgentRuntime

@Suite("Sandbox shared memory staging")
struct SandboxSharedMemoryStagingTests {
    private let snapshot = UUID().uuidString

    @Test("Sandboxes share memory only when their specs carry the same scope")
    func sharingFollowsTheScope() async throws {
        let host = try Host()
        defer { host.remove() }
        let project = UUID()

        let first = try await host.stage(snapshot, scope: project)
        let second = try await host.stage(snapshot, scope: project)
        let other = try await host.stage(snapshot, scope: UUID())
        let unscoped = try await host.stage(snapshot, scope: nil)

        #expect(first.shared && second.shared && other.shared && !unscoped.shared)
        #expect(try inode(first.path) == inode(second.path))
        #expect(Set(try [first, other, unscoped].map { try inode($0.path) }).count == 3)
    }

    @Test("Re-staging a jail never writes through to memory other sandboxes have mapped")
    func copyingOverALinkLeavesTheBaseAlone() async throws {
        let host = try Host()
        defer { host.remove() }
        let project = UUID()
        let first = try await host.stage(snapshot, scope: project)
        let second = try await host.stage(snapshot, scope: project)

        // A restore in place copies its own checkpoint to the same jail path.
        let checkpoint = host.root + "/checkpoint"
        try Data("private".utf8).write(to: URL(fileURLWithPath: checkpoint))
        try await host.runtime.reflinkCopy(from: checkpoint, to: first.path)

        #expect(try String(contentsOfFile: first.path, encoding: .utf8) == "private")
        #expect(try String(contentsOfFile: second.path, encoding: .utf8) == "golden memory")
    }

    @Test("When sharing is impossible the sandbox gets its own copy")
    func fallsBackToACopy() async throws {
        let host = try Host()
        defer { host.remove() }
        // A file where the store's directory belongs.
        try Data().write(to: URL(fileURLWithPath: host.root + "/jails/.shared-memory"))
        let staged = try await host.stage(snapshot, scope: UUID())
        #expect(!staged.shared)
        #expect(try String(contentsOfFile: staged.path, encoding: .utf8) == "golden memory")
    }

    private func inode(_ path: String) throws -> ino_t {
        var info = stat()
        try #require(lstat(path, &info) == 0)
        return info.st_ino
    }

    private struct Host {
        let root: String
        let runtime: FirecrackerSandboxRuntime
        private let jailer: SandboxJailerConfig

        init() throws {
            root = NSTemporaryDirectory() + "shared-memory-" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: root + "/jails", withIntermediateDirectories: true)
            try Data("golden memory".utf8).write(to: URL(fileURLWithPath: root + "/memory.snap"))
            let logger = Logger(label: "shared-memory-staging-test")
            let binary = root + "/firecracker"
            jailer = try SandboxJailerConfig(
                jailerBinaryPath: root + "/jailer", chrootBaseDir: root + "/jails", uidBase: 100000)
            runtime = try FirecrackerSandboxRuntime(
                logger: logger,
                client: FirecrackerClient(
                    firecrackerBinaryPath: binary, socketDirectory: root + "/sockets", logger: logger),
                imageService: SandboxImageService(logger: logger, cacheRootPath: root + "/images"),
                socketDirectory: root + "/sockets", sandboxStoragePath: root, guestImagePath: root + "/kernel",
                firecrackerBinaryPath: binary, jailer: jailer,
                jailUIDAllocator: SandboxJailUIDAllocator(uidBase: 100000), legacyJailerUIDBase: 100000,
                jailNewSandboxes: false, warmStartEnabled: false)
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }

        func stage(_ snapshot: String, scope: UUID?) async throws -> (path: String, shared: Bool) {
            // This user's own uid, so the private copy's chown also works outside root.
            let uid = geteuid() == 0 ? 100000 : geteuid()
            let plan = try SandboxJailPlan(
                sandboxId: UUID().uuidString, jailUID: uid, config: jailer,
                firecrackerBinaryPath: root + "/firecracker")
            let path = plan.hostPath(forInJail: SandboxJailPlan.snapshotMemoryPathInJail)
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let shared = try await runtime.stageJailMemory(
                from: root + "/memory.snap", plan: plan,
                spec: SandboxSpec(
                    image: "fixture", cpus: 1, memoryBytes: 128 * 1024 * 1024, memorySharingScope: scope),
                key: { .snapshot(id: snapshot, scope: $0) })
            return (path, shared)
        }
    }
}
#endif
