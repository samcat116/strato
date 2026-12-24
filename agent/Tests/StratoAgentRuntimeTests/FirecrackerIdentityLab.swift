#if os(Linux)
import Foundation
import Glibc
import Logging
import StratoAgentCore
import StratoShared
import SwiftFirecracker
import Testing
import X509

@testable import StratoAgentRuntime
@testable import StratoAgentSPIFFE

/// The sandbox runtime with real Firecracker and the jailer. Needs root and
/// /dev/kvm. LAB_ROOT holds firecracker, jailer, guest/ and rootfs.ext4;
/// LAB_WORK is an empty directory on a real filesystem.
@Suite("Firecracker identity lab", .serialized, .timeLimit(.minutes(20)))
struct FirecrackerIdentityLab {
    static let root = ProcessInfo.processInfo.environment["LAB_ROOT"] ?? "/lab"
    static let work = ProcessInfo.processInfo.environment["LAB_WORK"] ?? "/labwork"
    static let start = ContinuousClock.now
    static let digest = "sha256:" + String(repeating: "a", count: 64)

    static func log(_ items: Any...) {
        let text = items.map { "\($0)" }.joined(separator: " ")
        FileHandle.standardError.write(Data("LAB \(ContinuousClock.now - start) \(text)\n".utf8))
    }

    static func makeRuntime(_ source: FakeGuestCredentialSource) throws -> FirecrackerSandboxRuntime {
        var logger = Logger(label: "lab")
        logger.logLevel = .info
        let firecracker = root + "/firecracker"
        return try FirecrackerSandboxRuntime(
            logger: logger,
            client: FirecrackerClient(
                firecrackerBinaryPath: firecracker, socketDirectory: work + "/sockets", logger: logger),
            imageService: SandboxImageService(logger: logger, cacheRootPath: work + "/images"),
            socketDirectory: work + "/sockets", sandboxStoragePath: work + "/sandboxes",
            guestImagePath: root + "/guest", firecrackerBinaryPath: firecracker,
            jailer: SandboxJailerConfig(
                jailerBinaryPath: root + "/jailer", chrootBaseDir: work + "/jail", uidBase: 900_000,
                ipBinaryPath: "/usr/sbin/ip", tcBinaryPath: "/usr/sbin/tc"),
            jailUIDAllocator: SandboxJailUIDAllocator(uidBase: 900_000), legacyJailerUIDBase: 800_000,
            jailNewSandboxes: true, warmStartEnabled: false, guestCredentials: source)
    }

    static func seedImage() async throws {
        let cache = OCIRootfsCache(
            rootPath: work + "/images", ttl: 86400, maxSizeBytes: nil, logger: Logger(label: "cache"))
        let staging = try await cache.stagingDirectory(for: digest)
        try FileManager.default.copyItem(atPath: root + "/rootfs.ext4", toPath: staging + "/rootfs.ext4")
        let config = SandboxGuestConfig(
            entrypoint: ["/bin/client"], cmd: [],
            env: ["PATH=/bin", "SPIFFE_ENDPOINT_SOCKET=unix:///run/spire/sockets/agent.sock"],
            workingDir: "/", user: "1000:1000")
        try JSONEncoder().encode(config).write(to: URL(fileURLWithPath: staging + "/config.json"))
        _ = try await cache.publish(manifestDigest: digest)
    }

    static func clientLines(_ uds: String) async throws -> [String] {
        let c = try await VsockConnection.connect(udsPath: uds, port: 1024, timeout: 60)
        try await c.write(GuestControlProtocol.Request.streamLogs(sinceSeq: 1).encodedLine())
        var text = ""
        while let line = try? await c.nextLine(timeout: 3) {
            if case .log(_, _, _, let data) = try GuestControlProtocol.Response.decode(line: line) {
                text += String(decoding: data, as: UTF8.self)
            }
        }
        await c.close()
        return text.split(separator: "\n").map(String.init)
    }

    static func exec(_ argv: [String], _ uds: String) async throws -> String {
        let c = try await VsockConnection.connect(udsPath: uds, port: 1024, timeout: 60)
        try await c.write(GuestControlProtocol.Request.exec(.init(argv: argv)).encodedLine())
        var text = ""
        while let line = try await c.nextLine(timeout: 60) {
            switch try GuestControlProtocol.Response.decode(line: line) {
            case .output(_, _, let data): text += String(decoding: data, as: UTF8.self)
            case .execExit:
                await c.close()
                return text
            default: break
            }
        }
        return text
    }

    /// Waits until the client's newest certificate has `serial`.
    static func waitForClient(
        _ what: String, _ runtime: FirecrackerSandboxRuntime, _ id: String, _ credential: GuestCredential
    ) async throws -> [String] {
        let uds = try #require(await runtime.sandboxes[id]?.vsockUdsPath)
        let begun = ContinuousClock.now
        while true {
            let lines = try await clientLines(uds)
            let svids = lines.filter { $0.contains("CLIENT spiffe") }
            if let last = svids.last, try last.contains("serial \(serial(credential)) ") {
                log(what, "client has it after", ContinuousClock.now - begun)
                return svids
            }
            try #require(ContinuousClock.now - begun < .seconds(240), "\(what): \(lines.suffix(4))")
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    static func serial(_ credential: GuestCredential) throws -> String {
        // As Go prints it, in decimal.
        var decimal: [UInt8] = [0]
        for byte in try Certificate(derEncoded: credential.certificateChain[0]).serialNumber.bytes {
            var carry = Int(byte)
            for i in decimal.indices {
                let v = Int(decimal[i]) * 256 + carry
                decimal[i] = UInt8(v % 10)
                carry = v / 10
            }
            while carry > 0 {
                decimal.append(UInt8(carry % 10))
                carry /= 10
            }
        }
        while decimal.count > 1, decimal.last == 0 { decimal.removeLast() }
        return decimal.reversed().map(String.init).joined()
    }

    @Test func lifecycle() async throws {
        let pki = try SPIFFETestPKI()
        let source = FakeGuestCredentialSource()
        func issue(_ id: UUID) throws -> GuestCredential {
            let guest = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: id)
            let credential = try pki.makeGuestCredential(for: guest)
            source.publish(.issued(credential), for: guest)
            return credential
        }
        try await Self.seedImage()
        var runtime = try Self.makeRuntime(source)
        var spec = SandboxSpec(image: "lab.local/client:1", cpus: 1, memoryBytes: 256 * 1024 * 1024)
        spec.imageDigest = Self.digest

        let a = UUID(), b = UUID()
        let credentialA = try issue(a)
        let lease = try #require(await runtime.leaseJailUID(for: a.uuidString))
        await runtime.commitJailUID(lease)
        try await runtime.createSandbox(
            sandboxId: a.uuidString, spec: spec, registryCredential: nil, networkAttachments: [])
        Self.log("created")
        try await runtime.bootSandbox(sandboxId: a.uuidString)
        Self.log("booted, version", await runtime.sandboxes[a.uuidString]?.guestControlProtocolVersion as Any)
        _ = try await Self.waitForClient("boot", runtime, a.uuidString, credentialA)

        let uds = try #require(await runtime.sandboxes[a.uuidString]?.vsockUdsPath)
        var info = stat()
        #expect(lstat(uds + "_1025", &info) == 0)
        Self.log("socket", uds + "_1025", "uid", info.st_uid, "mode", String(info.st_mode & 0o7777, radix: 8))
        #expect(info.st_uid == lease.uid && info.st_mode & 0o7777 == 0o600)

        // Checkpoint with a live client, and go on.
        let snapshot = UUID()
        let result = try await runtime.snapshotSandbox(
            sandboxId: a.uuidString, snapshotId: snapshot.uuidString, mode: .resume)
        Self.log("checkpointed", result.guestControlProtocolVersion, result.guestCredentialNotAfter as Any)
        #expect(result.guestControlProtocolVersion == 6)
        let recorded = try #require(result.guestCredentialNotAfter)
        #expect(abs(recorded.timeIntervalSince(credentialA.notAfter)) < 1.5 && recorded >= credentialA.notAfter)
        let renewed = try issue(a)
        _ = try await Self.waitForClient("after checkpoint", runtime, a.uuidString, renewed)

        // Fork it. The fork's credential exists before the fork does.
        let credentialB = try issue(b)
        let leaseB = try #require(await runtime.leaseJailUID(for: b.uuidString))
        await runtime.commitJailUID(leaseB)
        var forkSpec = spec
        forkSpec.restoreFrom = SandboxSnapshotRef(snapshotId: snapshot, sourceSandboxId: a)
        try await runtime.createSandbox(
            sandboxId: b.uuidString, spec: forkSpec, registryCredential: nil, networkAttachments: [])
        Self.log("forked")
        let seen = try await Self.waitForClient("fork", runtime, b.uuidString, credentialB)
        Self.log("fork's client saw", seen)
        #expect(seen.allSatisfy { $0.lowercased().contains(b.uuidString.lowercased()) })

        // Restore the source in place.
        try await runtime.restoreSandbox(
            sandboxId: a.uuidString, snapshotId: snapshot.uuidString, artifacts: nil, networkAttachments: [])
        _ = try await Self.waitForClient("restore in place", runtime, a.uuidString, renewed)

        // Stop and start. In nested emulation a paused guest never comes back,
        // with or without identity, so this part needs a real host.
        if ProcessInfo.processInfo.environment["LAB_PAUSE"] != nil {
            try await runtime.shutdownSandbox(sandboxId: a.uuidString)
            #expect(await runtime.identityChannels[a.uuidString] == nil)
            try await runtime.bootSandbox(sandboxId: a.uuidString)
            let restarted = try issue(a)
            _ = try await Self.waitForClient("stop and start", runtime, a.uuidString, restarted)
        }

        // An agent restart: the old runtime is abandoned, not shut down.
        for id in [a, b] {
            let old = await runtime.identityChannels[id.uuidString]
            await old?.channel.close(guestIsLive: false)
        }
        runtime = try Self.makeRuntime(source)
        for (id, uid, theirs) in [(a, lease.uid, spec), (b, leaseB.uid, forkSpec)] {
            _ = await runtime.reserveJailUID(uid, for: id.uuidString)
            _ = try await runtime.adoptSandbox(sandboxId: id.uuidString, spec: theirs)
        }
        let adoptedA = try issue(a), adoptedB = try issue(b)
        _ = try await Self.waitForClient("agent restart", runtime, a.uuidString, adoptedA)
        _ = try await Self.waitForClient("agent restart, fork", runtime, b.uuidString, adoptedB)

        // Switched off.
        source.publish(.withheld(.disabled), for: GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: b))
        try await Task.sleep(for: .seconds(3))
        let udsB = try #require(await runtime.sandboxes[b.uuidString]?.vsockUdsPath)
        let listing = try await Self.exec(["/bin/ls", "/run/spire/sockets"], udsB)
        Self.log("off:", listing.isEmpty ? "no socket" : listing)
        #expect(!listing.contains("agent.sock"))

        for id in [a, b] { try await runtime.deleteSandbox(sandboxId: id.uuidString) }
        #expect(await runtime.identityChannels.isEmpty)
        Self.log("deleted; jail has", (try? FileManager.default.subpathsOfDirectory(atPath: Self.work + "/jail")) as Any)
        Self.log("PASSED ALL")
    }

    /// Stop and start over and over, before and after a restore, with identity
    /// on or off, to tell the channel's effect from everything else.
    @Test(arguments: [false, true]) func pauseCycles(identityOn: Bool) async throws {
        let pki = try SPIFFETestPKI()
        let source = FakeGuestCredentialSource()
        try await Self.seedImage()
        let runtime = try Self.makeRuntime(source)
        var spec = SandboxSpec(image: "lab.local/client:1", cpus: 1, memoryBytes: 256 * 1024 * 1024)
        spec.imageDigest = Self.digest
        let a = UUID()
        let guest = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: a)
        if identityOn { source.publish(.issued(try pki.makeGuestCredential(for: guest)), for: guest) }
        await runtime.commitJailUID(try #require(await runtime.leaseJailUID(for: a.uuidString)))
        try await runtime.createSandbox(
            sandboxId: a.uuidString, spec: spec, registryCredential: nil, networkAttachments: [])
        try await runtime.bootSandbox(sandboxId: a.uuidString)
        func cycles(_ phase: String) async throws {
            for n in 1...6 {
                // Alternate between a busy moment and a quiet one.
                try await Task.sleep(for: n.isMultiple(of: 2) ? .seconds(3) : .milliseconds(200))
                try await runtime.shutdownSandbox(sandboxId: a.uuidString)
                let begun = ContinuousClock.now
                var failures = 0
                while true {
                    do {
                        try await runtime.bootSandbox(sandboxId: a.uuidString)
                        break
                    } catch {
                        failures += 1
                        if failures > 3 { break }
                    }
                }
                Self.log("CYCLE identity", identityOn, phase, n, "failures", failures, ContinuousClock.now - begun)
                #expect(failures == 0)
            }
        }
        try await cycles("fresh")
        let snapshot = UUID()
        _ = try await runtime.snapshotSandbox(
            sandboxId: a.uuidString, snapshotId: snapshot.uuidString, mode: .resume)
        try await cycles("checkpointed")
        try await runtime.restoreSandbox(
            sandboxId: a.uuidString, snapshotId: snapshot.uuidString, artifacts: nil, networkAttachments: [])
        try await cycles("restored")
        try? await runtime.deleteSandbox(sandboxId: a.uuidString)
    }

    /// Suspend to disk and start again, with a client connected, twice. The
    /// certificate changes while the guest is away, so the client must get the
    /// new one from its reopened channel.
    @Test func suspension() async throws {
        let pki = try SPIFFETestPKI()
        let source = FakeGuestCredentialSource()
        try await Self.seedImage()
        let runtime = try Self.makeRuntime(source)
        var spec = SandboxSpec(image: "lab.local/client:1", cpus: 1, memoryBytes: 256 * 1024 * 1024)
        spec.imageDigest = Self.digest
        let a = UUID()
        let id = a.uuidString
        let guest = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: a)
        func issue() throws -> GuestCredential {
            let credential = try pki.makeGuestCredential(for: guest)
            source.publish(.issued(credential), for: guest)
            return credential
        }
        let first = try issue()
        await runtime.commitJailUID(try #require(await runtime.leaseJailUID(for: id)))
        try await runtime.createSandbox(sandboxId: id, spec: spec, registryCredential: nil, networkAttachments: [])
        try await runtime.bootSandbox(sandboxId: id)
        _ = try await Self.waitForClient("suspension boot", runtime, id, first)
        for generation in 1...2 {
            try await runtime.suspendSandbox(sandboxId: id, generation: Int64(generation), automatic: false)
            #expect(await runtime.identityChannels[id] == nil)
            Self.log("suspended", generation)
            let next = try issue()
            try await runtime.bootSandbox(sandboxId: id)
            _ = try await Self.waitForClient("suspension \(generation)", runtime, id, next)
        }
        try await runtime.deleteSandbox(sandboxId: id)
        #expect(await runtime.identityChannels.isEmpty)
        Self.log("SUSPENSION PASSED")
    }
}
#endif
