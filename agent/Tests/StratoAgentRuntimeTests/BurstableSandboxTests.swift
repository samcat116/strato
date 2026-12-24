#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoAgentKit
import StratoShared
import SwiftFirecracker
import Testing

@testable import StratoAgentRuntime

/// Runs burstable sandboxes in real jails and reads their limits back from the
/// kernel, on every path that starts a Firecracker process.
///
/// Opt-in, because it needs root, KVM and network access to pull an image. The
/// directory holds `firecracker`, `jailer` and `guest/`, a sandbox guest image:
///
///     sudo STRATO_BURSTABLE_SANDBOX_KIT=/path/to/kit \
///       swift test --package-path agent --filter BurstableSandboxTests
///
/// `TMPDIR` must be on a filesystem that allows device nodes, which a tmpfs
/// `/tmp` usually does not. Firecracker must be 1.16.2 or newer: before that,
/// the host can't reach a guest again after a pause and resume.
@Suite(
    "burstable limits in a real jail", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_BURSTABLE_SANDBOX_KIT"] != nil),
    .timeLimit(.minutes(10)))
struct BurstableSandboxTests {
    private static let mebibyte: Int64 = 1 << 20
    private static let uidBase: UInt32 = 1_600_000_000

    // Short, because UNIX socket paths below it must fit in 107 bytes.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strato-" + UUID().uuidString.prefix(8)).path

    private let kit = ProcessInfo.processInfo.environment["STRATO_BURSTABLE_SANDBOX_KIT"] ?? ""

    private func cgroup(of id: String) -> String {
        JailerOptions.cgroupDirectory(firecrackerBinaryPath: kit + "/firecracker", vmId: id)
    }

    private func makeRuntime() async throws -> FirecrackerSandboxRuntime {
        let logger = Logger(label: "burstable-sandbox")
        let runtime = try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(
                firecrackerBinaryPath: kit + "/firecracker", socketDirectory: root + "/sockets", logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: root + "/images"),
            socketDirectory: root + "/sockets", sandboxStoragePath: root + "/sandboxes",
            guestImagePath: kit + "/guest", firecrackerBinaryPath: kit + "/firecracker",
            jailer: SandboxJailerConfig(
                jailerBinaryPath: kit + "/jailer", chrootBaseDir: root + "/j", uidBase: Self.uidBase,
                ipBinaryPath: ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip"].first {
                    FileManager.default.isExecutableFile(atPath: $0)
                }),
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: Self.uidBase), legacyJailerUIDBase: Self.uidBase,
            jailNewSandboxes: true, warmStartEnabled: true)
        let host = BurstableHostSupport.jailedSandbox(jailsNewSandboxes: true, jailerBlockedReason: nil)
        #expect(host.unavailabilityReason == nil)
        await runtime.updateBurstableEnforcement(host.enforcement)
        return runtime
    }

    private func spec(weight: Int, from source: SandboxSnapshotRef? = nil) throws -> SandboxSpec {
        let policy = try WorkloadResourceClassPolicy(kind: .burstable, cpuWeight: weight, memoryHighPercent: 99)
        let memory = WorkloadMemoryReservation.sandbox(memoryBytes: 256 * Self.mebibyte)
        return SandboxSpec(
            image: "docker.io/library/alpine:3.22", cpus: 1, memoryBytes: memory.guestBytes,
            cmd: ["sleep", "100000"], restoreFrom: source,
            resourceClass: try WorkloadResourceClassSnapshot(
                classID: WorkloadResourceClassSnapshot.burstableID,
                siteID: try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")), revision: 2,
                policy: policy),
            admittedReservation: WorkloadAdmittedReservation(cpus: 1, memory: memory, policy: policy))
    }

    private func start(
        _ runtime: FirecrackerSandboxRuntime, _ id: String, _ spec: SandboxSpec
    ) async throws -> UInt32 {
        let lease = try #require(await runtime.leaseJailUID(for: id))
        await runtime.commitJailUID(lease)
        try await runtime.createSandbox(
            sandboxId: id, spec: spec, registryCredential: nil, networkAttachments: [])
        try await runtime.bootSandbox(sandboxId: id)
        return lease.uid
    }

    /// The kernel shows exactly the admitted limits, and the guest works.
    private func check(
        _ what: String, _ runtime: FirecrackerSandboxRuntime, _ id: String, _ spec: SandboxSpec,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let limits = try #require(
            try BurstableResourceLimits.plan(
                resourceClass: spec.resourceClass, guestGrantBytes: spec.memoryBytes,
                backendOverheadBytes: spec.admittedReservation.backendOverheadBytes))
        let evidence = await runtime.resourceLimitsEvidence(sandboxId: id, desired: limits)
        #expect(evidence.enforcementAcknowledged == .available(true), "\(what)", sourceLocation: sourceLocation)
        #expect(
            evidence.appliedMemoryMaxBytes == .available(384 * Self.mebibyte), "\(what)", sourceLocation: sourceLocation
        )
        #expect(
            evidence.appliedCPUWeight == .available(limits.desired.cpuWeight), "\(what)",
            sourceLocation: sourceLocation)
        #expect(evidence.cpuQuotaUnlimited == .available(true), "\(what)", sourceLocation: sourceLocation)
        #expect(
            evidence.ownedCgroupPath == cgroup(of: id), "\(what)", sourceLocation: sourceLocation)
        #expect(try await output(runtime, id, "echo up") == "up\n", "\(what)", sourceLocation: sourceLocation)
        print("BURSTABLE \(what): \(evidence)")
    }

    private func output(_ runtime: FirecrackerSandboxRuntime, _ id: String, _ script: String) async throws -> String {
        let (events, continuation) = AsyncStream<SandboxExecEvent>.makeStream()
        try await runtime.startExec(
            sandboxId: id, sessionId: UUID().uuidString,
            request: SandboxExecRequest(command: ["/bin/sh", "-c", script])
        ) { continuation.yield($0) }
        var text = Data()
        for await event in events {
            switch event {
            case .output(_, let data): text += data
            case .exited: return String(decoding: text, as: UTF8.self)
            case .closed(let reason): throw ConvergenceError.blocked(reason ?? "the exec session closed")
            case .started: break
            }
        }
        return ""
    }

    @Test("limits hold through cold and warm starts, forks, restores, restarts and an agent restart")
    func lifecycle() async throws {
        try FileManager.default.createDirectory(atPath: root + "/j", withIntermediateDirectories: true)
        var runtime = try await makeRuntime()
        let cold = UUID(), warm = UUID(), fork = UUID()
        do {
            let plain = try spec(weight: 100)
            var uids: [UUID: UInt32] = [:]
            uids[cold] = try await start(runtime, cold.uuidString, plain)
            try await check("cold start", runtime, cold.uuidString, plain)

            // Filling much of the guest's memory neither stalls nor kills it.
            let filled = try await output(
                runtime, cold.uuidString,
                "dd if=/dev/zero of=/tmp/fill bs=1M count=100 2>/dev/null; wc -c < /tmp/fill; rm /tmp/fill")
            #expect(filled == "\(100 * Self.mebibyte)\n")
            try await check("after filling memory", runtime, cold.uuidString, plain)

            // The first start of an image leaves a snapshot that later ones load.
            for _ in 0..<600 {
                let building = await !runtime.warmBuildsInFlight.isEmpty
                if !building { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let light = try spec(weight: 50)
            uids[warm] = try await start(runtime, warm.uuidString, light)
            try await check("warm start", runtime, warm.uuidString, light)

            let snapshot = UUID()
            _ = try await runtime.snapshotSandbox(
                sandboxId: cold.uuidString, snapshotId: snapshot.uuidString, mode: .resume)
            try await check("after a checkpoint", runtime, cold.uuidString, plain)
            let forked = try spec(weight: 25, from: SandboxSnapshotRef(snapshotId: snapshot, sourceSandboxId: cold))
            uids[fork] = try await start(runtime, fork.uuidString, forked)
            try await check("fork", runtime, fork.uuidString, forked)
            try await runtime.restoreSandbox(
                sandboxId: cold.uuidString, snapshotId: snapshot.uuidString, artifacts: nil, networkAttachments: [])
            try await check("restore in place", runtime, cold.uuidString, plain)

            try await runtime.shutdownSandbox(sandboxId: cold.uuidString)
            try await runtime.bootSandbox(sandboxId: cold.uuidString)
            try await check("stop and start", runtime, cold.uuidString, plain)

            // A new agent process finds the same guests with the same limits.
            runtime = try await makeRuntime()
            for (id, spec) in [(cold, plain), (warm, light), (fork, forked)] {
                _ = await runtime.reserveJailUID(try #require(uids[id]), for: id.uuidString)
                #expect(try await runtime.adoptSandbox(sandboxId: id.uuidString, spec: spec) == .running)
                try await check("agent restart", runtime, id.uuidString, spec)
            }
        } catch {
            Issue.record(error)
        }
        for id in [cold, warm, fork] {
            try? await runtime.deleteSandbox(sandboxId: id.uuidString)
            #expect(
                !FileManager.default.fileExists(atPath: cgroup(of: id.uuidString)),
                "deleting the sandbox must remove its cgroup")
        }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
