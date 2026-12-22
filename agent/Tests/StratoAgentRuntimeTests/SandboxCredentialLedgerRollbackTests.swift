#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import SwiftFirecracker
import Testing

@testable import StratoAgentRuntime

/// A create that fails after opening its credential record is rolled back
/// without a delete, so the rollback itself has to clean the record up.
@Suite("Sandbox credential ledger rollback")
struct SandboxCredentialLedgerRollbackTests {
    @Test("A failed create leaves no credential record behind")
    func failedCreateLeavesNoRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try makeRuntime(root: root)
        let sandboxId = UUID().uuidString
        let ledger = await runtime.credentialLedger

        // The guest image is missing, so this fails right after the record opens.
        await #expect(throws: (any Error).self) {
            try await runtime.createSandbox(
                sandboxId: sandboxId,
                spec: SandboxSpec(image: "fixture", cpus: 1, memoryBytes: 128 * 1024 * 1024),
                registryCredential: nil, networkAttachments: [])
        }
        #expect(try ledger.load(sandboxId: sandboxId) == SandboxCredentialLedger.noneHeld)

        try await runtime.prepareJailUIDRelease(for: sandboxId, jailUID: nil)
        #expect(try ledger.load(sandboxId: sandboxId) == nil)
    }

    private func makeRuntime(root: URL) throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "credential-ledger-rollback-test")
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
            jailNewSandboxes: false, warmStartEnabled: false)
    }
}
#endif
