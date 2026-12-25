#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime
@testable import SwiftFirecracker

@Suite("Failed sandbox wake staging")
struct SandboxFailedWakeStagingTests {
    private enum Failure: Error { case processStillRunning }

    @Test("A failed wake is suspended again only after its staged copies are gone")
    func stagedCopiesAreRemovedBeforeSuspended() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try makeRuntime(root: root)
        var record = SandboxSuspensionRecord(
            sandboxId: UUID(), snapshotId: UUID(), generation: 3, activityEpoch: 0, jailUID: 100000,
            spec: SandboxSpec(image: "fixture", cpus: 1, memoryBytes: 128 * 1024 * 1024))
        record.phase = .restoring
        let id = record.sandboxId.uuidString
        let plan = try await runtime.seedRestoringForTest(record)
        // What a copy that ran out of disk leaves behind.
        try FileManager.default.createDirectory(atPath: plan.jailRoot, withIntermediateDirectories: true)
        try Data("partial".utf8).write(
            to: URL(fileURLWithPath: plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail)))

        await #expect(throws: Failure.self) {
            try await runtime.settleFailedWake(record) { throw Failure.processStillRunning }
        }
        #expect(try await runtime.suspensionRecord(sandboxId: id)?.phase == .restoring)
        #expect(FileManager.default.fileExists(atPath: plan.jailDirectory))

        try await runtime.settleFailedWake(record) {}
        let settled = try await runtime.suspensionRecord(sandboxId: id)
        #expect(settled?.phase == .suspended)
        #expect(settled?.lastRestoreFailure == "restore failed")
        #expect(!FileManager.default.fileExists(atPath: plan.jailDirectory))
    }

    private func makeRuntime(root: URL) throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "failed-wake-staging-test")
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
    fileprivate func seedRestoringForTest(_ record: SandboxSuspensionRecord) throws -> SandboxJailPlan {
        let id = record.sandboxId.uuidString
        let plan = try jailPlan(for: id, recordedUID: record.jailUID)
        try saveSuspension(record)
        sandboxes[id] = Managed(
            spec: record.spec, rootfsPath: plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail),
            configPath: plan.hostPath(forInJail: SandboxJailPlan.configPathInJail),
            vsockUdsPath: plan.jailRoot + "/missing.vsock", identityNonce: "fixture", jail: plan,
            manager: FirecrackerManager(socketPath: plan.jailRoot + "/missing-api"), lastExitCode: nil)
        return plan
    }
}
#endif
