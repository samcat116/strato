#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime
@testable import SwiftFirecracker

/// The flat-layout fixture uses real process discovery and a Firecracker
/// API stand-in. Jailed disk tests start after proof, since reading other
/// processes' roots requires privileges the test runner may not have.
@Suite("Sandboxes that lost their microVM")
struct SandboxLostMicroVMTests {
    /// The files get another owner only for root. Anyone else keeps their own.
    fileprivate static let uid: UInt32 = geteuid() == 0 ? 100001 : geteuid()

    @Test("A sandbox whose process is gone is stopped, or exited if it had finished", arguments: [nil, 3])
    func lostProcessIsNotUnknown(exitCode: Int?) async throws {
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            try await runtime.seedLostForTest(id, exitCode: exitCode)
            #expect(try await runtime.getSandboxStatus(sandboxId: id) == (exitCode == nil ? .stopped : .exited))
            #expect(await runtime.hasLostMicroVM(sandboxId: id))
            try await runtime.shutdownSandbox(sandboxId: id)
        }
    }

    @Test("A missing socket is insufficient until the process exits, then rebuild preserves the disk")
    func proveLossAndRebuild() async throws {
        try await withRuntime(jailed: false) { runtime, root in
            let id = UUID().uuidString
            try await runtime.seedLostForTest(id)
            let process = try Process.run(
                URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c", "while :; do sleep 0.1; done", "firecracker", "--api-sock", root.path + "/api", "--id", id,
                ])
            let lostWhileLive = await runtime.hasLostMicroVM(sandboxId: id)
            process.terminate()
            process.waitUntilExit()
            #expect(!lostWhileLive)
            #expect(await runtime.sandboxes[id]?.processConfirmedGone == false)
            try #require(await runtime.hasLostMicroVM(sandboxId: id))
            #expect(await runtime.sandboxes[id]?.processConfirmedGone == true)
            try await runtime.rebuildSandbox(sandboxId: id, networkAttachments: [])
            let rebuilt = try #require(await runtime.sandboxes[id])
            #expect(!rebuilt.processConfirmedGone)
            #expect(try await rebuilt.manager.getInstanceInfo().state == .notStarted)
            #expect(try Data(contentsOf: URL(fileURLWithPath: rebuilt.rootfsPath)) == Data("disk".utf8))
            let config = try Data(contentsOf: URL(fileURLWithPath: rebuilt.configPath))
            #expect(try SandboxConfigDrive.decode(fromBlockImage: config).identityNonce == "the-first-nonce")
            #expect(try await !runtime.keptDisk(sandboxId: id, jailed: false).isComplete)
            try await runtime.deleteSandbox(sandboxId: id)
        }
    }

    @Test("A checkpoint or suspension in flight replaces the process on purpose")
    func busySandboxIsNotLost() async throws {
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            try await runtime.seedLostForTest(id)
            await runtime.setBusyForTest(id, true)
            #expect(await runtime.hasLostMicroVM(sandboxId: id) == false)
            #expect(try await runtime.getSandboxStatus(sandboxId: id) == .unknown)
            await runtime.setBusyForTest(id, false)
            #expect(await runtime.hasLostMicroVM(sandboxId: id))
        }
    }

    @Test("The proof that a process is gone does not carry over to a new one")
    func newProcessNeedsItsOwnProof() async throws {
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            let plan = try await runtime.seedLostForTest(id)
            await runtime.replaceManagerForTest(id, plan: plan)
            #expect(await runtime.sandboxes[id]?.processConfirmedGone == false)
        }
    }

    @Test(
        "Only a sandbox that has resumed boots from its disk; before that its checkpoint is the newer state",
        arguments: [
            SandboxSuspensionRecord.Phase.capturing, .verified, .destroying, .suspended, .restoring, .resuming,
            .resumed,
        ])
    func checkpointComesFirst(phase: SandboxSuspensionRecord.Phase) async throws {
        try await withRuntime { runtime, _ in
            let id = UUID()
            try await runtime.seedLostForTest(id.uuidString)
            try await runtime.saveSuspension(Self.record(id, phase: phase))
            #expect(await runtime.hasLostMicroVM(sandboxId: id.uuidString) == (phase == .resumed))

            let adopted = try await runtime.adoptLostForTest(id.uuidString)
            #expect(adopted == (phase == .resumed ? .stopped : nil))
        }
    }

    @Test("A rebuild that fails keeps the disk, and the sandbox can be started again")
    func failedRebuildKeepsTheDisk() async throws {
        try await withRuntime { runtime, root in
            let id = UUID().uuidString
            let plan = try await runtime.seedLostForTest(id)
            // There is no jailer here, so the new process can't start. By then
            // the old jail is gone.
            for _ in 0..<2 {
                await #expect(throws: (any Error).self) {
                    try await runtime.rebuildSandbox(sandboxId: id, networkAttachments: [])
                }
                #expect(!FileManager.default.fileExists(atPath: plan.jailDirectory))
                let kept = SandboxKeptDisk(baseDirectory: root.path + "/jails", sandboxId: id)
                #expect(try Data(contentsOf: URL(fileURLWithPath: kept.rootfsPath)) == Data("disk".utf8))
                #expect(await runtime.hasLostMicroVM(sandboxId: id))
                #expect(try await runtime.getSandboxStatus(sandboxId: id) == .stopped)
            }
            // The agent restarts before the next attempt.
            #expect(try await runtime.adoptLostForTest(id) == .stopped)
            #expect(await runtime.sandboxes[id]?.identityNonce == "the-first-nonce")
        }
    }

    @Test("A sandbox that was created again can still be restored from an older checkpoint")
    func restoreAfterCreatingAgain() async throws {
        try await withRuntime(jailed: false) { runtime, root in
            let id = UUID().uuidString
            let snapshotId = UUID().uuidString
            try await runtime.seedLostForTest(id)
            let archive = await runtime.snapshotDirectory(id, snapshotId: snapshotId)
            try FileManager.default.createDirectory(atPath: archive, withIntermediateDirectories: true)
            for file in SandboxSnapshotArtifactKind.knownCases {
                try Data("checkpoint".utf8).write(to: URL(fileURLWithPath: archive + "/" + file.filename))
            }
            try Self.configImage(for: id, nonce: "the-checkpoint-nonce")
                .write(to: URL(fileURLWithPath: archive + "/config.img"))
            let socket = try #require(await runtime.sandboxes[id]).vsockUdsPath
            try FileManager.default.createDirectory(
                atPath: URL(fileURLWithPath: socket).deletingLastPathComponent().path, withIntermediateDirectories: true
            )
            let pong =
                #"{"type":"pong","sandbox_id":"\#(id)","nonce":"the-checkpoint-nonce","#
                + #""control_protocol_version":\#(SandboxGuestControlProtocol.currentVersion)}"#
            try Data("\(socket)\n\(pong)\n".utf8)
                .write(to: URL(fileURLWithPath: root.path + "/firecracker.guest"))

            try await runtime.restoreSandbox(
                sandboxId: id, snapshotId: snapshotId, artifacts: nil, networkAttachments: [])
            let restored = try #require(await runtime.sandboxes[id])
            #expect(restored.identityNonce == "the-checkpoint-nonce")
            #expect(restored.guestControlProtocolVersion == SandboxGuestControlProtocol.currentVersion)
            #expect(try Data(contentsOf: URL(fileURLWithPath: restored.rootfsPath)) == Data("checkpoint".utf8))
            try await runtime.deleteSandbox(sandboxId: id)
        }
    }

    @Test("After a host reboot a sandbox is stopped and keeps its disk")
    func adoptedWithoutAProcess() async throws {
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            let plan = try await runtime.seedLostForTest(id)
            #expect(try await runtime.adoptLostForTest(id) == .stopped)
            #expect(await runtime.hasLostMicroVM(sandboxId: id))
            #expect(try await runtime.adoptSandbox(sandboxId: id, spec: Self.spec, jailUID: Self.uid) == .stopped)
            let disk = URL(fileURLWithPath: plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail))
            #expect(try Data(contentsOf: disk) == Data("disk".utf8))
        }
    }

    @Test("A sandbox that may still have a process is not adopted without one")
    func unprovenProcessBlocksAdoption() async throws {
        struct StillRunning: Error {}
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            try await runtime.seedLostForTest(id)
            await #expect(throws: StillRunning.self) {
                try await runtime.adoptLostForTest(id) { throw StillRunning() }
            }
            #expect(await runtime.sandboxes[id] == nil)
        }
    }

    @Test("Without its own disk a sandbox is left to be created again", arguments: ["missing", "foreign", "planted"])
    func unusableDiskIsNotAdopted(problem: String) async throws {
        try await withRuntime { runtime, _ in
            let id = UUID().uuidString
            let plan = try await runtime.seedLostForTest(id, configFor: problem == "foreign" ? UUID().uuidString : nil)
            let rootfs = plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail)
            if problem != "foreign" { try FileManager.default.removeItem(atPath: rootfs) }
            if problem == "planted" {
                try FileManager.default.createSymbolicLink(atPath: rootfs, withDestinationPath: "/etc/passwd")
            }
            #expect(try await runtime.adoptLostForTest(id) == nil)
        }
    }

    @Test("A disk that can't be inspected blocks adoption, so that it isn't replaced from the image")
    func uninspectableDiskIsNotMissing() async throws {
        try await withRuntime { runtime, root in
            let id = UUID().uuidString
            try await runtime.seedLostForTest(id)
            let kept = root.path + "/jails/.kept-disks"
            try FileManager.default.createSymbolicLink(atPath: kept, withDestinationPath: kept)
            await #expect(throws: SandboxKeptDisk.KeptDiskError.self) { try await runtime.adoptLostForTest(id) }
            #expect(await runtime.sandboxes[id] == nil)
        }
    }

    @Test("A microVM that an earlier agent may not have finished building is told from a finished one")
    func unfinishedRebuildIsRecognized() async throws {
        try await withRuntime { runtime, root in
            let id = UUID()
            let sid = id.uuidString
            let plan = try await runtime.seedLostForTest(sid)
            #expect(try await !runtime.isUnfinishedRebuild(sandboxId: sid, state: .notStarted, jailed: true))
            try SandboxKeptDisk(baseDirectory: root.path + "/jails", sandboxId: sid).keep(
                rootfs: plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail),
                config: plan.hostPath(forInJail: SandboxJailPlan.configPathInJail), owner: Self.uid)
            #expect(try await runtime.isUnfinishedRebuild(sandboxId: sid, state: .notStarted, jailed: true))
            #expect(try await !runtime.isUnfinishedRebuild(sandboxId: sid, state: .running, jailed: true))
            try await runtime.saveSuspension(Self.record(id, phase: .restoring))
            #expect(try await !runtime.isUnfinishedRebuild(sandboxId: sid, state: .notStarted, jailed: true))
        }
    }

    fileprivate static func record(_ id: UUID, phase: SandboxSuspensionRecord.Phase) -> SandboxSuspensionRecord {
        var record = SandboxSuspensionRecord(
            sandboxId: id, snapshotId: UUID(), generation: 3, activityEpoch: 0, jailUID: uid, spec: spec)
        record.phase = phase
        return record
    }

    fileprivate static let spec = SandboxSpec(image: "fixture", cpus: 1, memoryBytes: 128 * 1024 * 1024)

    fileprivate static func configImage(for id: String, nonce: String) throws -> Data {
        try SandboxConfigDrive(
            sandboxId: id, identityNonce: nonce,
            guestConfig: SandboxGuestConfig(entrypoint: ["/bin/true"], cmd: [], env: [], workingDir: "/", user: "0:0"),
            spec: spec
        ).blockImage(minimumBytes: SandboxConfigDrive.standardBlockImageBytes)
    }

    private func withRuntime(
        jailed: Bool = true, _ body: (FirecrackerSandboxRuntime, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fc-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = root.path + "/guest"
        try Self.writeGuestImage(at: guest)
        let logger = Logger(label: "lost-microvm-test")
        let binary = root.path + "/firecracker"
        if !jailed {
            try fakeFirecrackerScript.write(toFile: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
        }
        let sockets = root.path + "/sockets"
        let runtime = try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(firecrackerBinaryPath: binary, socketDirectory: sockets, logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: root.path + "/images"),
            socketDirectory: sockets, sandboxStoragePath: root.path + "/sandboxes", guestImagePath: guest,
            firecrackerBinaryPath: binary,
            jailer: SandboxJailerConfig(
                jailerBinaryPath: root.path + "/missing-jailer", chrootBaseDir: root.path + "/jails", uidBase: 100000),
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: 100000), legacyJailerUIDBase: 100000,
            jailNewSandboxes: jailed, warmStartEnabled: false)
        try await body(runtime, root)
    }

    private static func writeGuestImage(at directory: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for name in ["vmlinux", "initramfs"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        }
        let manifest: [String: Any] = [
            "schemaVersion": SandboxGuestImage.supportedSchemaVersion, "version": "test", "capabilities": [String](),
            "artifacts": [
                [
                    "arch": CPUArchitecture.current == .arm64 ? "aarch64" : "x86_64", "kernel": "vmlinux",
                    "initramfs": "initramfs",
                    "bootArgs": "",
                ]
            ],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: URL(fileURLWithPath: directory + "/" + SandboxGuestImage.manifestName))
    }
}

extension FirecrackerSandboxRuntime {
    @discardableResult
    fileprivate func seedLostForTest(
        _ id: String, exitCode: Int? = nil, configFor: String? = nil
    ) throws -> SandboxJailPlan {
        let uid = SandboxLostMicroVMTests.uid
        let plan = try jailPlan(for: id, recordedUID: uid)
        let rootfs = plan.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail)
        let config = plan.hostPath(forInJail: SandboxJailPlan.configPathInJail)
        try FileManager.default.createDirectory(atPath: plan.jailRoot, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: URL(fileURLWithPath: rootfs))
        try SandboxLostMicroVMTests.configImage(for: configFor ?? id, nonce: "the-first-nonce")
            .write(to: URL(fileURLWithPath: config))
        if jailNewSandboxes && geteuid() == 0 {
            for path in [rootfs, config] { try chownPath(path, uid: uid, gid: uid) }
        }
        sandboxes[id] = Managed(
            spec: SandboxLostMicroVMTests.spec, rootfsPath: rootfs, configPath: config,
            vsockUdsPath: plan.vsockUDSHostPath, identityNonce: "the-first-nonce", jail: jailNewSandboxes ? plan : nil,
            manager: FirecrackerManager(socketPath: plan.jailRoot + "/missing-api"), lastExitCode: exitCode,
            processConfirmedGone: jailNewSandboxes)
        return plan
    }

    /// A later agent life that finds this sandbox without a process.
    fileprivate func adoptLostForTest(
        _ id: String, confirmGone: () async throws -> Void = {}
    ) async throws -> SandboxStatus? {
        sandboxes.removeValue(forKey: id)
        _ = await reserveJailUID(SandboxLostMicroVMTests.uid, for: id)
        return try await adoptSandboxWithoutProcess(
            sandboxId: id, spec: SandboxLostMicroVMTests.spec, jailUID: SandboxLostMicroVMTests.uid,
            confirmGone: confirmGone)
    }

    fileprivate func replaceManagerForTest(_ id: String, plan: SandboxJailPlan) {
        sandboxes[id]?.manager = FirecrackerManager(socketPath: plan.jailRoot + "/another-api")
    }

    fileprivate func setBusyForTest(_ id: String, _ busy: Bool) {
        if busy { checkpointing.insert(id) } else { checkpointing.remove(id) }
    }
}
#endif
