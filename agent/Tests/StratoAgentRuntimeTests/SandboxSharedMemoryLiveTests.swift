#if os(Linux)
import Foundation
import Glibc
import Logging
import StratoAgentCore
import StratoShared
import SwiftFirecracker
import Testing

@testable import StratoAgentRuntime

/// The agent's own warm-start and fork paths on real KVM. Needs root, the
/// Firecracker binaries and a sandbox guest image:
/// STRATO_LIVE_DIR (scratch), STRATO_LIVE_GUEST (guest image directory).
private let environment = ProcessInfo.processInfo.environment

@Suite("Sandbox shared memory on KVM", .enabled(if: environment["STRATO_LIVE_DIR"] != nil))
struct SandboxSharedMemoryLiveTests {
    @Test("Warm starts and forks of one project share memory, and cleanup removes it", .timeLimit(.minutes(10)))
    func endToEnd() async throws {
        let root = try #require(environment["STRATO_LIVE_DIR"]) + "/run-" + UUID().uuidString.lowercased().prefix(8)
        let guest = try #require(environment["STRATO_LIVE_GUEST"])
        try FileManager.default.createDirectory(atPath: root + "/jails", withIntermediateDirectories: true)
        var logger = Logger(label: "live")
        logger.logLevel = .info
        let binary = "/usr/local/bin/firecracker"
        let base: UInt32 = 1_500_000_000
        let jailer = try SandboxJailerConfig(
            jailerBinaryPath: "/usr/local/bin/jailer", chrootBaseDir: root + "/jails", uidBase: base,
            ipBinaryPath: ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip"].first {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        let runtime = try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(
                firecrackerBinaryPath: binary, socketDirectory: root + "/sockets", logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: root + "/images"),
            socketDirectory: root + "/sockets", sandboxStoragePath: root + "/sandboxes", guestImagePath: guest,
            firecrackerBinaryPath: binary, jailer: jailer,
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: base), legacyJailerUIDBase: base,
            jailNewSandboxes: true, warmStartEnabled: true)

        let project = UUID()
        var made: [String] = []
        func create(_ scope: UUID?, from source: SandboxSnapshotRef? = nil) async throws -> (id: String, ms: Int) {
            let id = UUID().uuidString
            let spec = SandboxSpec(
                image: environment["STRATO_LIVE_IMAGE"] ?? "docker.io/library/alpine:3.22", cpus: 1,
                memoryBytes: 256 << 20, cmd: ["sleep", "100000"], restoreFrom: source, memorySharingScope: scope)
            let lease = try #require(await runtime.leaseJailUID(for: id))
            await runtime.commitJailUID(lease)
            made.append(id)
            let start = ContinuousClock.now
            try await runtime.createSandbox(
                sandboxId: id, spec: spec, registryCredential: nil, networkAttachments: [])
            try await runtime.bootSandbox(sandboxId: id)
            return (id, Int((ContinuousClock.now - start) / .milliseconds(1)))
        }
        func memory(_ id: String) async throws -> stat {
            let plan = try await runtime.jailPlan(for: id)
            var info = stat()
            try #require(lstat(plan.hostPath(forInJail: SandboxJailPlan.snapshotMemoryPathInJail), &info) == 0)
            return info
        }
        func bases() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: root + "/jails/.shared-memory")) ?? []).sorted()
        }
        func pss(_ uid: UInt32) -> Int {
            let pids = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
            for pid in pids where Int(pid) != nil {
                var info = stat()
                guard lstat("/proc/" + pid, &info) == 0, info.st_uid == uid,
                    let rollup = try? String(contentsOfFile: "/proc/\(pid)/smaps_rollup", encoding: .utf8),
                    let line = rollup.split(separator: "\n").first(where: { $0.hasPrefix("Pss:") })
                else { continue }
                return (Int(line.split(separator: " ")[1]) ?? 0) / 1024
            }
            return -1
        }
        func report(_ name: String, _ made: (id: String, ms: Int)) async throws {
            let info = try await memory(made.id)
            let uid = try await runtime.jailPlan(for: made.id).uid
            print(
                "LIVE \(name): \(made.ms) ms, inode \(info.st_ino), links \(info.st_nlink), owner \(info.st_uid),",
                "mode \(String(info.st_mode & 0o777, radix: 8)), PSS \(pss(uid)) MB")
        }

        do {
            let cold = try await create(project)
            print("LIVE cold: \(cold.ms) ms")
            let warmRoot = root + "/sandboxes/warm-snapshots"
            for _ in 0..<600 {
                let building = await !runtime.warmBuildsInFlight.isEmpty
                if !building { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            print("LIVE warm cache:", (try? FileManager.default.contentsOfDirectory(atPath: warmRoot)) ?? [])

            let first = try await create(project)
            let second = try await create(project)
            let other = try await create(UUID())
            let unscoped = try await create(nil)
            for (name, sandbox) in [
                ("warm 1", first), ("warm 2", second), ("other project", other), ("no scope", unscoped),
            ] { try await report(name, sandbox) }
            let warm = try await memory(first.id)
            #expect(try await memory(second.id).st_ino == warm.st_ino)
            #expect(warm.st_uid == 0 && warm.st_mode & 0o777 == 0o444 && warm.st_nlink == 3)
            #expect(try await memory(other.id).st_ino != warm.st_ino)
            #expect(try await memory(unscoped.id).st_uid != 0)

            // The guests work, and what one writes the other never sees.
            #expect(try await output(runtime, first.id, "echo one > /dev/shm/x; cat /dev/shm/x") == "one\n")
            #expect(try await output(runtime, second.id, "cat /dev/shm/x 2>/dev/null || echo none") == "none\n")

            let snapshot = UUID()
            _ = try await runtime.snapshotSandbox(
                sandboxId: first.id, snapshotId: snapshot.uuidString, mode: .resume)
            let source = SandboxSnapshotRef(
                snapshotId: snapshot, sourceSandboxId: try #require(UUID(uuidString: first.id)))
            let forkA = try await create(project, from: source)
            let forkB = try await create(project, from: source)
            try await report("fork 1", forkA)
            try await report("fork 2", forkB)
            #expect(try await memory(forkA.id).st_ino == memory(forkB.id).st_ino)
            #expect(try await output(runtime, forkB.id, "cat /dev/shm/x") == "one\n")
            print("LIVE bases:", bases())

            try await runtime.deleteSandboxSnapshot(sandboxId: first.id, snapshotId: snapshot.uuidString)
            #expect(!bases().contains { $0.contains("snapshot-") })
            #expect(try await output(runtime, forkA.id, "cat /dev/shm/x") == "one\n")
        } catch {
            Issue.record(error)
        }
        for id in made {
            let plan = try? await runtime.jailPlan(for: id)
            do {
                try await runtime.deleteSandbox(sandboxId: id)
                try await runtime.prepareJailUIDRelease(for: id, jailUID: plan?.uid)
                try await runtime.releaseJailUID(for: id)
            } catch { Issue.record(error) }
        }
        #expect(bases().isEmpty)
        print("LIVE bases after cleanup:", bases())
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
            case .closed(let reason): throw LiveError(reason: reason)
            case .started: break
            }
        }
        return ""
    }

    private struct LiveError: Error { let reason: String? }
}
#endif
