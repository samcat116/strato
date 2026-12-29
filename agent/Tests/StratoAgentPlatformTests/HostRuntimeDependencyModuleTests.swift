import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

/// A host filesystem under test control, so lost mounts, read-only remounts,
/// and permission changes can be reproduced without root.
final class ScriptedHostFileSystem: HostRuntimeFileSystem, @unchecked Sendable {
    struct State {
        var directories: [String: UInt64] = [:]
        var files: Set<String> = []
        var executables: Set<String> = []
        var readWritable: Set<String> = []
        var readOnly: Set<String> = []
        var unwritable: [String: String] = [:]
        var probeWrites = 0
    }

    let state = Mutex(State())

    func update(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }

    func directory(atPath path: String) -> (isDirectory: Bool, device: UInt64)? {
        state.withLock { state in
            if let device = state.directories[path] { return (true, device) }
            return state.files.contains(path) ? (false, 1) : nil
        }
    }

    func isReadOnlyFilesystem(atPath path: String) -> Bool { state.withLock { $0.readOnly.contains(path) } }

    func probeWrite(inDirectory directory: String) -> String? {
        state.withLock { state in
            state.probeWrites += 1
            return state.unwritable[directory]
        }
    }

    func exists(atPath path: String) -> Bool {
        state.withLock { $0.files.contains(path) || $0.directories[path] != nil }
    }

    func isExecutableFile(atPath path: String) -> Bool { state.withLock { $0.executables.contains(path) } }

    func isReadWritable(atPath path: String) -> Bool { state.withLock { $0.readWritable.contains(path) } }
}

@Suite("Host runtime dependency modules")
struct HostRuntimeDependencyModuleTests {
    private static let storage = [
        HostStorageLocation(path: "/var/lib/strato/vms", configKey: "vm_storage_dir"),
        HostStorageLocation(path: "/var/lib/strato/volumes", configKey: "volume_storage_dir"),
        HostStorageLocation(path: "/var/lib/strato/images", configKey: "image_cache_dir"),
    ]

    private func healthyStorage() -> ScriptedHostFileSystem {
        let fileSystem = ScriptedHostFileSystem()
        fileSystem.update { state in
            for location in Self.storage { state.directories[location.path] = 42 }
        }
        return fileSystem
    }

    @Test("Healthy storage reports healthy and withdraws every placement backend when it fails")
    func storageHealthyAndScope() async {
        let module = HostStorageDependencyModule(locations: Self.storage, fileSystem: healthyStorage())
        let inspection = await module.inspect()
        #expect(inspection.isHealthy)
        #expect(inspection.supervisorState == .notApplicable)
        #expect(Set(module.affectedCapabilities) == [.qemuPlacement, .firecrackerPlacement, .sandboxPlacement])
        #expect(module.role == .storage)
    }

    @Test("A storage path named twice is checked once")
    func storageDeduplicatesPaths() async {
        let fileSystem = healthyStorage()
        let module = HostStorageDependencyModule(
            locations: Self.storage + [HostStorageLocation(path: "/var/lib/strato/vms", configKey: "other")],
            fileSystem: fileSystem)
        _ = await module.inspect()
        #expect(fileSystem.state.withLock { $0.probeWrites } == 3)
    }

    @Test(
        "Each storage failure names the path and config key and is reported, never repaired",
        arguments: [
            ("missing", "is missing"),
            ("not-directory", "is not a directory"),
            ("read-only", "read-only filesystem"),
            ("unwritable", "is not writable by the agent: Permission denied"),
        ])
    func storageFailures(failure: String, expected: String) async {
        let fileSystem = healthyStorage()
        let path = "/var/lib/strato/volumes"
        fileSystem.update { state in
            switch failure {
            case "missing":
                state.directories[path] = nil
            case "not-directory":
                state.directories[path] = nil
                state.files.insert(path)
            case "read-only":
                state.readOnly.insert(path)
            default:
                state.unwritable[path] = "Permission denied"
            }
        }
        let inspection = await HostStorageDependencyModule(locations: Self.storage, fileSystem: fileSystem).inspect()
        #expect(inspection.functionalState == .unhealthy)
        #expect(inspection.reason?.code == .functionalProbeFailed)
        let message = inspection.reason?.message ?? ""
        #expect(message.contains(path))
        #expect(message.contains("volume_storage_dir"))
        #expect(message.contains(expected))
        // A missing directory is never recreated behind a lost mount.
        if failure == "missing" {
            #expect(fileSystem.directory(atPath: path) == nil)
        }
    }

    @Test("A path that moves to another filesystem is a lost mount until the agent restarts")
    func storageDeviceChange() async {
        let fileSystem = healthyStorage()
        let module = HostStorageDependencyModule(locations: Self.storage, fileSystem: fileSystem)
        #expect(await module.inspect().isHealthy)

        // The mount went away and the mount point now resolves on the root
        // filesystem: still a writable directory, but not the storage.
        fileSystem.update { $0.directories["/var/lib/strato/vms"] = 1 }
        let moved = await module.inspect()
        #expect(moved.functionalState == .unhealthy)
        #expect(moved.reason?.message.contains("moved from filesystem device 42 to 1") == true)

        // Remounting restores the original device and health.
        fileSystem.update { $0.directories["/var/lib/strato/vms"] = 42 }
        #expect(await module.inspect().isHealthy)
    }

    @Test("qemu-img removal withdraws only QEMU placement")
    func qemuImg() async {
        let fileSystem = ScriptedHostFileSystem()
        fileSystem.update { $0.executables.insert("/usr/bin/qemu-img") }
        let module = QemuImgDependencyModule(path: "/usr/bin/qemu-img", fileSystem: fileSystem)
        #expect(module.affectedCapabilities == [.qemuPlacement])
        #expect(await module.inspect().isHealthy)

        fileSystem.update { $0.executables.remove("/usr/bin/qemu-img") }
        let missing = await module.inspect()
        #expect(missing.functionalState == .unhealthy)
        #expect(missing.reason?.code == .missingBinary)
    }

    @Test("Firecracker checks binary, KVM, and socket directory, and never affects QEMU")
    func firecracker() async {
        let fileSystem = ScriptedHostFileSystem()
        fileSystem.update { state in
            state.executables.insert("/usr/bin/firecracker")
            state.files.insert("/dev/kvm")
            state.readWritable.insert("/dev/kvm")
            state.directories["/run/strato/firecracker"] = 7
        }
        let module = FirecrackerDependencyModule(
            binaryPath: "/usr/bin/firecracker", socketDirectory: "/run/strato/firecracker",
            fileSystem: fileSystem)
        #expect(Set(module.affectedCapabilities) == [.firecrackerPlacement, .sandboxPlacement])
        #expect(!module.affectedCapabilities.contains(.qemuPlacement))
        #expect(await module.inspect().isHealthy)

        fileSystem.update { $0.readWritable.remove("/dev/kvm") }
        let kvm = await module.inspect()
        #expect(kvm.functionalState == .unhealthy)
        #expect(kvm.reason?.code == .functionalProbeFailed)
        #expect(kvm.reason?.message.contains("/dev/kvm is not readable and writable") == true)

        fileSystem.update { state in
            state.readWritable.insert("/dev/kvm")
            state.unwritable["/run/strato/firecracker"] = "Read-only file system"
        }
        let socket = await module.inspect()
        #expect(socket.reason?.message.contains("socket directory /run/strato/firecracker is not writable") == true)

        fileSystem.update { state in
            state.unwritable = [:]
            state.executables.remove("/usr/bin/firecracker")
        }
        let binary = await module.inspect()
        #expect(binary.reason?.code == .missingBinary)

        fileSystem.update { $0.executables.insert("/usr/bin/firecracker") }
        #expect(await module.inspect().isHealthy)
    }

    @Test("A missing, incomplete or foreign sandbox guest image withdraws only sandbox placement")
    func sandboxGuestImage() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strato-guest-image-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        func module(_ architecture: CPUArchitecture) -> SandboxGuestImageDependencyModule {
            SandboxGuestImageDependencyModule(path: directory.path, architecture: architecture)
        }
        #expect(module(.x8664).affectedCapabilities == [.sandboxPlacement])

        let missing = await module(.x8664).inspect()
        #expect(missing.functionalState == .unhealthy)
        #expect(missing.reason?.message.contains("manifest not found") == true)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(
            """
            {"schemaVersion": 2, "version": "v", "capabilities": [], "artifacts": [
              {"arch": "x86_64", "kernel": "vmlinux", "initramfs": "initramfs", "bootArgs": ""}]}
            """.utf8
        ).write(to: directory.appendingPathComponent("guest.json"))
        try Data().write(to: directory.appendingPathComponent("vmlinux"))
        let incomplete = await module(.x8664).inspect()
        #expect(incomplete.functionalState == .unhealthy)
        #expect(incomplete.reason?.message.contains("artifact missing") == true)

        try Data().write(to: directory.appendingPathComponent("initramfs"))
        #expect(await module(.x8664).inspect().isHealthy)
        #expect(await module(.arm64).inspect().reason?.message.contains("no artifacts for aarch64") == true)
    }

    @Test("A probe still blocked on a hung filesystem is reported, not stacked")
    func hungProbeIsBounded() async throws {
        let gate = BlockingProbeGate(label: "test.hung")
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let hung = Task {
            await gate.run {
                started.signal()
                release.wait()
                return true
            }
        }
        // Darwin refuses a semaphore wait written straight into an async
        // function. The probe signals within moments, so the wait is short.
        let waitUntilStarted = { started.wait() }
        waitUntilStarted()

        let module = QemuImgDependencyModule(
            path: "/usr/bin/qemu-img", fileSystem: ScriptedHostFileSystem(), gate: gate)
        let stuck = await module.inspect()
        #expect(stuck.functionalState == .unhealthy)
        #expect(stuck.reason?.code == .commandTimedOut)

        release.signal()
        #expect(await hung.value == true)
        // Once the stuck probe returns, the next check runs normally.
        #expect(await module.inspect().reason?.code == .missingBinary)
    }

    @Test("The manager turns a lost mount into an unhealthy observation and back, with hysteresis")
    func managerTransitions() async throws {
        let fileSystem = healthyStorage()
        let manager = try NodeDependencyManager(
            modules: [HostStorageDependencyModule(locations: Self.storage, fileSystem: fileSystem)],
            logger: Logger(label: "test"))
        #expect(await manager.refresh().first?.functionalState == .healthy)

        fileSystem.update { $0.directories["/var/lib/strato/images"] = nil }
        #expect(await manager.refresh().first?.functionalState == .degraded)
        let unhealthy = try #require(await manager.refresh().first)
        #expect(unhealthy.functionalState == .unhealthy)
        #expect(!unhealthy.permitsDependentWork)
        #expect(unhealthy.id == .hostStorage)

        fileSystem.update { $0.directories["/var/lib/strato/images"] = 42 }
        #expect(await manager.refresh().first?.functionalState == .starting)
        #expect(await manager.refresh().first?.functionalState == .healthy)
    }
}

@Suite("Host runtime observation reporting")
struct HostRuntimeObservationReportingTests {
    private func observation(_ id: NodeDependencyID, _ capabilities: [NodeCapability]) -> NodeDependencyObservation {
        NodeDependencyObservation(
            id: id, role: .compute, desiredState: .required, ownership: .observeOnly,
            supervisorState: .notApplicable, compatibility: .compatible, functionalState: .healthy,
            checkedAt: Date(), affectedCapabilities: capabilities)
    }

    @Test("Host-runtime observations go only to a peer that agreed to decode them")
    func filtersByAgreement() {
        let observations = [
            observation(.libvirt, [.qemuPlacement]),
            observation(.hostStorage, [.qemuPlacement, .firecrackerPlacement, .sandboxPlacement]),
            observation(.qemuImg, [.qemuPlacement]),
            observation(.firecracker, [.firecrackerPlacement, .sandboxPlacement]),
            observation(.sandboxGuestImage, [.sandboxPlacement]),
        ]
        let legacy = NodeDependencyObservation.reportable(observations, agreedCapabilities: [])
        #expect(legacy.map(\.id) == [.libvirt])
        let registration = NodeDependencyObservation.reportable(observations, agreedCapabilities: nil)
        #expect(registration.map(\.id) == [.libvirt])
        let agreed = NodeDependencyObservation.reportable(
            observations, agreedCapabilities: [AgentProtocolCompatibility.hostRuntimeDependencies])
        #expect(agreed == observations)
    }
}

@Suite("Live host runtime filesystem")
struct LiveHostRuntimeFileSystemTests {
    @Test("Reads a real directory, probes it without leaving files, and reports a missing path")
    func liveFacts() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strato-host-runtime-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fileSystem = LiveHostRuntimeFileSystem()

        let facts = try #require(fileSystem.directory(atPath: directory))
        #expect(facts.isDirectory)
        #expect(!fileSystem.isReadOnlyFilesystem(atPath: directory))
        #expect(fileSystem.probeWrite(inDirectory: directory) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)

        let missing = directory + "/absent"
        #expect(fileSystem.directory(atPath: missing) == nil)
        #expect(fileSystem.probeWrite(inDirectory: missing) != nil)
        #expect(!fileSystem.exists(atPath: missing))
    }
}
