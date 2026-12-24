#if os(Linux)
import Foundation
import Logging
import NIOConcurrencyHelpers
import StratoShared
import Testing
import X509

@testable import StratoAgentSPIFFE

/// The agent's VM identity service, with a real VM on the kernel's AF_VSOCK.
/// run.sh boots the VM and sets the environment. Never commit this file.
@Suite("VM identity lab", .serialized, .timeLimit(.minutes(180)))
struct VMIdentityLab {
    static let env = ProcessInfo.processInfo.environment
    static let work = env["LAB_WORK"] ?? "/labwork"
    static let start = ContinuousClock.now
    static let slow = Double(env["LAB_SLOW"] ?? "1") ?? 1

    static func log(_ items: Any...) {
        let text = items.map { "\($0)" }.joined(separator: " ")
        FileHandle.standardError.write(Data("LAB \(ContinuousClock.now - start) \(text)\n".utf8))
    }

    /// The installer exactly as cloud-init gets it from this build.
    @Test func renderInstaller() throws {
        try Data(GuestIdentityBootstrap.installScript(release: GuestIdentityBootstrap.defaultRelease).utf8)
            .write(to: URL(fileURLWithPath: Self.work + "/install.sh"))
    }

    /// Run a command as root in the VM.
    static func inVM(_ command: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [work + "/vmsh", command]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func wait(_ what: String, _ seconds: Double, _ done: () async throws -> Bool) async throws {
        let begun = ContinuousClock.now
        while try await !done() {
            try #require(ContinuousClock.now - begun < .seconds(seconds * slow), "timed out: \(what)")
            try await Task.sleep(for: .milliseconds(300))
        }
        log(what, "after", ContinuousClock.now - begun)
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

    /// The lab's stand-in for the rest of the agent: certificates, and which VM
    /// holds the context ID.
    final class Host: Sendable {
        let vm: GuestWorkload
        let source = FakeGuestCredentialSource()
        let pki: SPIFFETestPKI
        let isPlaced = NIOLockedValueBox(true)
        let strangers = NIOLockedValueBox(Set<UInt32>())
        let current = NIOLockedValueBox<VMGuestIdentityService?>(nil)

        init() throws {
            vm = GuestWorkload(kind: GuestWorkload.Kind.vm, id: try #require(UUID(uuidString: env["LAB_VM"] ?? "")))
            pki = try SPIFFETestPKI()
        }

        func startService() async throws {
            let contextID = try #require(UInt32(env["LAB_CID"] ?? ""))
            var logger = Logger(label: "lab")
            logger.logLevel = .info
            let service = VMGuestIdentityService(source: source, logger: logger) { [self] caller in
                guard caller == contextID else {
                    if strangers.withLockedValue({ $0.insert(caller).inserted }) { log("stranger", caller) }
                    return nil
                }
                return isPlaced.withLockedValue { $0 } ? vm.id : nil
            }
            current.withLockedValue { $0 = service }
            await service.start(retryInterval: .seconds(1))
        }

        func presence() async -> GuestIdentityPresence {
            await current.withLockedValue { $0 }?.presence(vmID: vm.id) ?? .absent
        }
        var isConnected: Bool {
            get async { if case .connected = await presence() { true } else { false } }
        }

        func issue() throws -> GuestCredential {
            let credential = try pki.makeGuestCredential(for: vm)
            source.publish(.issued(credential), for: vm)
            return credential
        }

        /// The client's own words, as journald has them.
        func client(_ count: Int = 200) async throws -> [String] {
            try await inVM("journalctl -u lab-client -o cat -n \(count) --no-pager")
                .split(separator: "\n").map(String.init).filter { $0.contains("CLIENT") }
        }

        func waitForClient(_ what: String, _ credential: GuestCredential, _ seconds: Double = 120) async throws {
            let wanted = "CLIENT \(credential.identity.uri) serial \(try serial(credential)) "
            try await wait("\(what): client has the new certificate", seconds) {
                try await client().last { $0.contains("CLIENT spiffe") }?.contains(wanted) == true
            }
        }
    }

    /// Everything one agent process does. Ends without shutting the service
    /// down, so the VM sees the process die.
    @Test func firstProcess() async throws {
        let host = try Host()
        host.source.publish(.issuing, for: host.vm)
        try await host.startService()

        // First boot: cloud-init downloads, verifies and starts the daemon.
        try await Self.wait("daemon installed and connected", 600) { await host.isConnected }
        Self.log("presence", await host.presence())
        try await Self.wait("ssh", 300) { try await Self.inVM("echo up").contains("up") }
        Self.log("transport:", try await Self.inVM("lsmod | grep -E '^vmw_vsock_virtio_transport '; uname -r"))

        // Not issued yet: the daemon is there, the client is told to retry.
        try await Self.wait("not issued: client gets Unavailable", 240) {
            try await host.client().contains { $0.contains("Unavailable") }
        }
        var credential = try host.issue()
        try await host.waitForClient("first certificate", credential)

        for n in 1...3 {
            credential = try host.issue()
            try await host.waitForClient("rotation \(n)", credential, 30)
        }
        let inode = try await Self.inVM("stat -c %i /run/spire/sockets/agent.sock")

        // Off: served nothing, and still not mistaken for a missing daemon.
        host.source.publish(.withheld(.disabled), for: host.vm)
        try await Self.wait("off: client lost its stream", 30) {
            try await host.client(1).last?.contains("error") == true
        }
        try await Task.sleep(for: .seconds(5))
        #expect(await host.isConnected, "presence must survive switching identity off")
        let whileOff = try await host.client().filter { $0.contains("CLIENT spiffe") }.count
        credential = try host.issue()
        try await host.waitForClient("on again", credential)
        let extra = try await host.client().filter { $0.contains("CLIENT spiffe") }.count - whileOff
        #expect(extra <= 1, "nothing may be served while off")

        // Moved away: the context ID is nobody's.
        host.isPlaced.withLockedValue { $0 = false }
        await host.current.withLockedValue { $0 }?.remove(vmID: host.vm.id)
        try await Task.sleep(for: .seconds(5))
        #expect(await !host.isConnected)
        host.isPlaced.withLockedValue { $0 = true }
        credential = try host.issue()
        try await host.waitForClient("back on this host", credential)
        try await Self.wait("back on this host: presence", 90) { await host.isConnected }

        // The daemon stops: that, and only that, reads as absent.
        _ = try await Self.inVM("systemctl stop strato-guest-identity.socket strato-guest-identity.service")
        try await Self.wait("daemon stopped: absent", 30) { await host.presence() == .absent }
        _ = try await Self.inVM("systemctl start strato-guest-identity.socket strato-guest-identity.service")
        try await Self.wait("daemon started: connected", 90) { await host.isConnected }
        credential = try host.issue()
        try await host.waitForClient("daemon restarted", credential)

        // The VM reboots by itself.
        let boot = try await Self.inVM("cat /proc/sys/kernel/random/boot_id")
        _ = try await Self.inVM("systemctl reboot")
        try await Self.wait("reboot: absent", 120) { await host.presence() == .absent }
        try await Self.wait("reboot: connected", 600) { await host.isConnected }
        try await Self.wait("reboot: ssh", 300) {
            let now = try await Self.inVM("cat /proc/sys/kernel/random/boot_id")
            return !now.isEmpty && now != boot
        }
        credential = try host.issue()
        try await host.waitForClient("rebooted", credential, 240)

        // An orderly agent restart.
        let old = host.current.withLockedValue { $0 }
        await old?.shutdown()
        Self.log("service shut down")
        try await Task.sleep(for: .seconds(8))
        try await host.startService()
        credential = try host.issue()
        try await host.waitForClient("agent restarted", credential)
        try await Self.wait("agent restarted: presence", 90) { await host.isConnected }
        Self.log("socket inode before the reboot", inode.trimmingCharacters(in: .whitespacesAndNewlines))
        Self.log("PASSED FIRST")
    }

    /// The next agent process, after the first one died with its connections.
    @Test func secondProcess() async throws {
        let host = try Host()
        let credential = try host.issue()
        try await host.startService()
        try await Self.wait("new process: connected", 120) { await host.isConnected }
        try await host.waitForClient("new process", credential)
        let inode = try await Self.inVM("stat -c %i /run/spire/sockets/agent.sock")
        #expect(!inode.isEmpty)
        // No key, certificate or token reached the VM's disk through cloud-init.
        let leaked = try await Self.inVM(
            "grep -rlE 'PRIVATE KEY|spiffe://' /var/lib/cloud/instance/user-data.txt /etc/systemd/system 2>/dev/null")
        #expect(leaked.isEmpty)
        Self.log("install log:", try await Self.inVM("grep -h 'Strato guest identity' /var/log/cloud-init-output.log"))
        _ = try await Self.inVM("systemctl poweroff")
        try await Self.wait("powered off: absent", 120) { await host.presence() == .absent }
        await host.current.withLockedValue { $0 }?.shutdown()
        Self.log("PASSED ALL")
    }
}
#endif
