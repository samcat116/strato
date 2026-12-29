import Foundation
import StratoShared

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Recurring storage and runtime prerequisites (STR-343).
//
// Registration runs the host preflight once per connection, so a host that
// loses a mount, goes read-only, or loses a binary while connected used to keep
// advertising placement it could no longer serve. These modules re-check the
// same facts on the dependency observation loop, outside the heartbeat path,
// and withdraw only the placement each one affects. Unlike the startup
// preflight they never create anything: a missing directory is reported, not
// replaced, because creating it would hide a lost mount behind an empty
// directory on the root filesystem.

// MARK: - Bounded blocking probes

/// Runs blocking filesystem probes off the cooperative thread pool, one at a
/// time.
///
/// A `stat` or `open` on a hung network filesystem can block indefinitely. The
/// dependency manager already abandons an inspection after its time budget,
/// but abandoning does not unblock the thread. Running the probe on a private
/// queue keeps it off Swift's cooperative pool, and refusing to start a second
/// probe while one is still stuck bounds the damage to one thread.
public final class BlockingProbeGate: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var inFlight = false

    public init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    /// The probe's result, or nil when an earlier probe has not returned yet.
    public func run<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T? {
        let started = lock.withLock { () -> Bool in
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        guard started else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async {
                let value = body()
                self.lock.withLock { self.inFlight = false }
                continuation.resume(returning: value)
            }
        }
    }
}

/// The inspection reported when a previous probe is still blocked.
private func stuckProbeInspection(_ what: String) -> NodeDependencyInspection {
    NodeDependencyInspection(
        supervisorState: .notApplicable,
        compatibility: .compatible,
        functionalState: .unhealthy,
        reason: NodeDependencyFailureReason(
            code: .commandTimedOut,
            message: "the previous \(what) check has not returned; the filesystem may be hung"))
}

private func inspection(
    failures: [String], code: NodeDependencyFailureCode, installedVersion: String? = nil
) -> NodeDependencyInspection {
    guard !failures.isEmpty else {
        return NodeDependencyInspection(
            supervisorState: .notApplicable, installedVersion: installedVersion, compatibility: .compatible,
            functionalState: .healthy)
    }
    return NodeDependencyInspection(
        supervisorState: .notApplicable,
        installedVersion: installedVersion,
        compatibility: .compatible,
        functionalState: .unhealthy,
        reason: NodeDependencyFailureReason(code: code, message: failures.joined(separator: "; ")))
}

// MARK: - Filesystem facade

/// The filesystem facts the host-runtime modules read. Production uses
/// `LiveHostRuntimeFileSystem`; tests substitute a scripted one so mount loss,
/// read-only remounts, and permission changes can be reproduced without root.
public protocol HostRuntimeFileSystem: Sendable {
    /// Whether `path` is a directory, and the device it lives on; nil when it
    /// does not exist.
    func directory(atPath path: String) -> (isDirectory: Bool, device: UInt64)?
    /// Whether the filesystem holding `path` is mounted read-only.
    func isReadOnlyFilesystem(atPath path: String) -> Bool
    /// Create and remove a probe file in `directory`; the error text on failure.
    func probeWrite(inDirectory directory: String) -> String?
    /// Whether `path` exists at all.
    func exists(atPath path: String) -> Bool
    /// Whether `path` is an executable regular file.
    func isExecutableFile(atPath path: String) -> Bool
    /// Whether `path` can be opened for reading and writing.
    func isReadWritable(atPath path: String) -> Bool
}

public struct LiveHostRuntimeFileSystem: HostRuntimeFileSystem {
    public init() {}

    public func directory(atPath path: String) -> (isDirectory: Bool, device: UInt64)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return ((info.st_mode & S_IFMT) == S_IFDIR, UInt64(info.st_dev))
    }

    public func isReadOnlyFilesystem(atPath path: String) -> Bool {
        var info = statvfs()
        guard statvfs(path, &info) == 0 else { return false }
        return (UInt(info.f_flag) & UInt(ST_RDONLY)) != 0
    }

    public func probeWrite(inDirectory directory: String) -> String? {
        let probe = (directory as NSString).appendingPathComponent(".strato-health-probe-\(getpid())")
        let descriptor = open(probe, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard descriptor >= 0 else { return String(cString: strerror(errno)) }
        close(descriptor)
        unlink(probe)
        return nil
    }

    public func exists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func isExecutableFile(atPath path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    public func isReadWritable(atPath path: String) -> Bool {
        access(path, R_OK | W_OK) == 0
    }
}

// MARK: - Host storage

/// One configured storage directory and the config key an operator would
/// change to move it.
public struct HostStorageLocation: Sendable, Equatable {
    public let path: String
    public let configKey: String

    public init(path: String, configKey: String) {
        self.path = path
        self.configKey = configKey
    }
}

/// VM storage, volume storage, and the image cache: present, still on the
/// filesystem they were on when first observed, writable, and not on a
/// read-only filesystem. Every placement backend writes there, so a failure
/// withdraws all of them.
public struct HostStorageDependencyModule: NodeDependencyModule {
    public let id: NodeDependencyID = .hostStorage
    public let role: NodeDependencyRole = .storage
    public let affectedCapabilities: [NodeCapability] = [
        .qemuPlacement, .firecrackerPlacement, .sandboxPlacement,
    ]

    private let locations: [HostStorageLocation]
    private let fileSystem: any HostRuntimeFileSystem
    private let gate: BlockingProbeGate
    private let baselines: Baselines

    /// The device each path was first seen on. A later device change means
    /// the path now resolves to a different filesystem — most often a mount
    /// that went away and left the mount point on the root filesystem.
    private final class Baselines: @unchecked Sendable {
        private let lock = NSLock()
        private var devices: [String: UInt64] = [:]

        func check(_ path: String, device: UInt64) -> UInt64? {
            lock.withLock {
                guard let baseline = devices[path] else {
                    devices[path] = device
                    return nil
                }
                return baseline == device ? nil : baseline
            }
        }
    }

    public init(
        locations: [HostStorageLocation],
        fileSystem: any HostRuntimeFileSystem = LiveHostRuntimeFileSystem(),
        gate: BlockingProbeGate = BlockingProbeGate(label: "strato.dependency.host-storage")
    ) {
        // One check per distinct path, whichever key named it first.
        var seen: Set<String> = []
        self.locations = locations.filter { seen.insert($0.path).inserted }
        self.fileSystem = fileSystem
        self.gate = gate
        self.baselines = Baselines()
    }

    public func inspect() async -> NodeDependencyInspection {
        let locations = self.locations
        let fileSystem = self.fileSystem
        let baselines = self.baselines
        guard
            let failures = await gate.run({
                locations.compactMap { Self.failure(for: $0, fileSystem: fileSystem, baselines: baselines) }
            })
        else { return stuckProbeInspection("storage") }
        return inspection(failures: failures, code: .functionalProbeFailed)
    }

    private static func failure(
        for location: HostStorageLocation, fileSystem: any HostRuntimeFileSystem, baselines: Baselines
    ) -> String? {
        let path = location.path
        guard let directory = fileSystem.directory(atPath: path) else {
            return "\(path) (\(location.configKey)) is missing; if it is a mount point, the mount is gone"
        }
        guard directory.isDirectory else {
            return "\(path) (\(location.configKey)) is not a directory"
        }
        if let baseline = baselines.check(path, device: directory.device) {
            return "\(path) (\(location.configKey)) moved from filesystem device \(baseline) to "
                + "\(directory.device); the mount it was on may be gone. Restore the mount, or restart the agent "
                + "to accept the new filesystem"
        }
        if fileSystem.isReadOnlyFilesystem(atPath: path) {
            return "\(path) (\(location.configKey)) is on a read-only filesystem"
        }
        if let error = fileSystem.probeWrite(inDirectory: path) {
            return "\(path) (\(location.configKey)) is not writable by the agent: \(error)"
        }
        return nil
    }
}

// MARK: - qemu-img

/// The binary the agent creates and converts VM disks and volumes with.
public struct QemuImgDependencyModule: NodeDependencyModule {
    public let id: NodeDependencyID = .qemuImg
    public let role: NodeDependencyRole = .storage
    public let affectedCapabilities: [NodeCapability] = [.qemuPlacement]

    private let path: String
    private let fileSystem: any HostRuntimeFileSystem
    private let gate: BlockingProbeGate

    public init(
        path: String,
        fileSystem: any HostRuntimeFileSystem = LiveHostRuntimeFileSystem(),
        gate: BlockingProbeGate = BlockingProbeGate(label: "strato.dependency.qemu-img")
    ) {
        self.path = path
        self.fileSystem = fileSystem
        self.gate = gate
    }

    public func inspect() async -> NodeDependencyInspection {
        let path = self.path
        let fileSystem = self.fileSystem
        guard let executable = await gate.run({ fileSystem.isExecutableFile(atPath: path) }) else {
            return stuckProbeInspection("qemu-img")
        }
        return inspection(
            failures: executable ? [] : ["qemu-img is missing or not executable at \(path)"],
            code: .missingBinary)
    }
}

// MARK: - Firecracker

/// The Firecracker binary, KVM access, and the directory Firecracker API
/// sockets live in. Firecracker VMs and sandboxes both need all three; QEMU
/// needs none of them, so a failure here leaves QEMU placement alone. A version
/// that is too old counts as a failure.
public struct FirecrackerDependencyModule: NodeDependencyModule {
    public let id: NodeDependencyID = .firecracker
    public let role: NodeDependencyRole = .compute
    public let affectedCapabilities: [NodeCapability] = [.firecrackerPlacement, .sandboxPlacement]

    private let binaryPath: String
    private let kvmPath: String
    private let socketDirectory: String?
    private let version: @Sendable () async -> String?
    private let fileSystem: any HostRuntimeFileSystem
    private let gate: BlockingProbeGate

    public init(
        binaryPath: String,
        kvmPath: String = "/dev/kvm",
        socketDirectory: String?,
        version: @escaping @Sendable () async -> String? = { nil },
        fileSystem: any HostRuntimeFileSystem = LiveHostRuntimeFileSystem(),
        gate: BlockingProbeGate = BlockingProbeGate(label: "strato.dependency.firecracker")
    ) {
        self.binaryPath = binaryPath
        self.kvmPath = kvmPath
        self.socketDirectory = socketDirectory
        self.version = version
        self.fileSystem = fileSystem
        self.gate = gate
    }

    public func inspect() async -> NodeDependencyInspection {
        let (binaryPath, kvmPath, socketDirectory, fileSystem) =
            (self.binaryPath, self.kvmPath, self.socketDirectory, self.fileSystem)
        guard
            let result = await gate.run({ () -> (failures: [String], missingBinary: Bool) in
                var failures: [String] = []
                let missingBinary = !fileSystem.isExecutableFile(atPath: binaryPath)
                if missingBinary {
                    failures.append("Firecracker binary is missing or not executable at \(binaryPath)")
                }
                if !fileSystem.exists(atPath: kvmPath) {
                    failures.append("\(kvmPath) is not present")
                } else if !fileSystem.isReadWritable(atPath: kvmPath) {
                    failures.append("\(kvmPath) is not readable and writable by the agent")
                }
                if let socketDirectory {
                    if fileSystem.directory(atPath: socketDirectory)?.isDirectory != true {
                        failures.append("Firecracker socket directory \(socketDirectory) is missing")
                    } else if let error = fileSystem.probeWrite(inDirectory: socketDirectory) {
                        failures.append("Firecracker socket directory \(socketDirectory) is not writable: \(error)")
                    }
                }
                return (failures, missingBinary)
            })
        else { return stuckProbeInspection("Firecracker") }
        let installedVersion = result.missingBinary ? nil : await version()
        return inspection(
            failures: result.failures, code: result.missingBinary ? .missingBinary : .functionalProbeFailed,
            installedVersion: installedVersion
        ).judged(by: .firecracker, version: installedVersion)
    }
}

// MARK: - Sandbox guest image

/// The guest base image every sandbox boots from, checked the way a sandbox
/// uses it: a current manifest with a build for this CPU, and that build's
/// files. Firecracker VMs do not use it, so an unusable image withdraws only
/// sandbox placement.
public struct SandboxGuestImageDependencyModule: NodeDependencyModule {
    public let id: NodeDependencyID = .sandboxGuestImage
    public let role: NodeDependencyRole = .compute
    public let affectedCapabilities: [NodeCapability] = [.sandboxPlacement]

    private let path: String
    private let architecture: CPUArchitecture
    private let gate: BlockingProbeGate

    public init(
        path: String,
        architecture: CPUArchitecture = .current,
        gate: BlockingProbeGate = BlockingProbeGate(label: "strato.dependency.sandbox-guest-image")
    ) {
        self.path = path
        self.architecture = architecture
        self.gate = gate
    }

    public func inspect() async -> NodeDependencyInspection {
        let (path, architecture) = (path, architecture)
        let failures = await gate.run { () -> [String] in
            do {
                _ = try SandboxGuestImage.resolve(atDirectory: path, architecture: architecture)
                return []
            } catch {
                return [error.localizedDescription]
            }
        }
        guard let failures else { return stuckProbeInspection("sandbox guest image") }
        return inspection(failures: failures, code: .functionalProbeFailed)
    }
}
