#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentRuntime
@testable import SwiftFirecracker

@Suite("Suspension storage budget")
struct SandboxSuspensionBudgetTests {
    @Test("a checkpoint that outgrew its admitted storage is refused before anything is written")
    func refusesCheckpointOverBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try Self.makeRuntime(root: root)
        let id = UUID()
        try await runtime.seedJailedSandboxForTest(id, root: root)
        let admitted = try await runtime.suspensionStorage(sandboxId: id.uuidString).requiredBytes

        // The guest writes after the agent compared its size with the budget.
        let rootfs = try FileHandle(forWritingTo: root.appendingPathComponent("rootfs.ext4"))
        try rootfs.seekToEnd()
        try rootfs.write(contentsOf: Data(repeating: 1, count: 8 << 20))
        try rootfs.close()

        await #expect {
            try await runtime.suspendSandbox(
                sandboxId: id.uuidString, generation: 2, automatic: false, storageBudgetBytes: admitted)
        } throws: { error in
            guard case .sourceNotReady = error as? ConvergenceError else { return false }
            return true
        }
        let store = SandboxSuspensionStore(directory: root.path + "/suspension-records")
        #expect(try store.load(sandboxId: id) == nil)
    }

    @Test("A sandbox isn't paused for a checkpoint that its host couldn't load again")
    func refusesUnloadableCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try Self.makeRuntime(root: root)
        try installScript("#!/bin/sh\necho 'Firecracker v1.19.0'\n", at: root.path + "/missing-firecracker")
        let id = UUID()
        try await runtime.seedJailedSandboxForTest(id, root: root)
        #expect(try await runtime.suspensionStorage(sandboxId: id.uuidString).requiredBytes > 0)

        await runtime.setVersionForTest("1.17.0", of: id)
        for attempt in [
            { _ = try await runtime.suspensionStorage(sandboxId: id.uuidString) },
            {
                try await runtime.suspendSandbox(
                    sandboxId: id.uuidString, generation: 2, automatic: false, storageBudgetBytes: .max)
            },
        ] as [() async throws -> Void] {
            await #expect {
                try await attempt()
            } throws: { error in
                guard case .snapshotNeedsFirecracker("1.17.0", "1.19.0") = error as? SandboxRuntimeError
                else { return false }
                return true
            }
        }
        let store = SandboxSuspensionStore(directory: root.path + "/suspension-records")
        #expect(try store.load(sandboxId: id) == nil)
    }

    private static func makeRuntime(root: URL) throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "suspension-budget-test")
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
            jailNewSandboxes: true, warmStartEnabled: false)
    }
}

extension FirecrackerSandboxRuntime {
    fileprivate func setVersionForTest(_ version: String, of id: UUID) {
        sandboxes[id.uuidString]?.firecrackerVersion = version
    }

    fileprivate func seedJailedSandboxForTest(_ id: UUID, root: URL) throws {
        let rootfs = root.path + "/rootfs.ext4"
        let config = root.path + "/config.img"
        try Data(repeating: 1, count: 1 << 20).write(to: URL(fileURLWithPath: rootfs))
        try Data(repeating: 1, count: 4096).write(to: URL(fileURLWithPath: config))
        suspensionGuards[id.uuidString, default: SandboxSuspensionGuard()]
            .updateIntent(generation: 2, desiredRunning: false)
        sandboxes[id.uuidString] = Managed(
            spec: SandboxSpec(image: "fixture", cpus: 1, memoryBytes: 128 << 20),
            rootfsPath: rootfs, configPath: config, vsockUdsPath: root.path + "/guest.sock",
            identityNonce: "nonce",
            jail: try SandboxJailPlan(
                sandboxId: id.uuidString, jailUID: 100001,
                config: SandboxJailerConfig(
                    jailerBinaryPath: root.path + "/missing-jailer", chrootBaseDir: root.path + "/jails",
                    uidBase: 100000),
                firecrackerBinaryPath: root.path + "/missing-firecracker"),
            manager: FirecrackerManager(socketPath: root.path + "/missing-api"), lastExitCode: nil)
    }
}
#endif
