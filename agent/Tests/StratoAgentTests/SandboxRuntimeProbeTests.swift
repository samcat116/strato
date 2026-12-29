import Foundation
import Testing
import StratoShared
@testable import StratoAgentCore

@Suite("Sandbox Runtime Probe Tests")
struct SandboxRuntimeProbeTests {

    private let firecrackerAvailable = HypervisorSupport(
        type: .firecracker,
        available: true,
        accelerated: true
    )

    private let firecrackerUnavailable = HypervisorSupport(
        type: .firecracker,
        available: false,
        accelerated: false,
        unavailabilityReason: "/dev/kvm not present"
    )

    /// A path that exists on every host running these tests.
    private let presentPath = "/bin/ls"
    private let missingPath = "/nonexistent/sandbox/guest"

    @Test("the runtime (issue #421) has landed: the build gate no longer forces the capability off")
    func buildGateOpenWithRuntime() throws {
        // With every host prerequisite satisfied the probe reports capable.
        // The reconciler drives desired sandboxes on every current build.
        let dir = try makeGuestImage(capabilities: [])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: dir)

        #expect(report.capable)
        #expect(report.unavailabilityReason == nil)
    }

    @Test("capable when Firecracker is usable and the guest image is present")
    func capableWithAllPrerequisites() throws {
        let dir = try makeGuestImage(capabilities: [])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: dir)

        #expect(report.capable)
        #expect(report.unavailabilityReason == nil)
    }

    @Test("not capable when the guest image is for another CPU")
    func foreignGuestImage() throws {
        let dir = try makeGuestImage(capabilities: [], arch: "aarch64")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: dir, architecture: .x8664)

        #expect(!report.capable)
        #expect(report.unavailabilityReason?.contains("no artifacts for x86_64") == true)
    }

    @Test("not capable when a file of the guest image is missing", arguments: ["vmlinux", "initramfs"])
    func incompleteGuestImage(missing: String) throws {
        let dir = try makeGuestImage(
            capabilities: [], files: ["vmlinux", "initramfs"].filter { $0 != missing })
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(firecracker: firecrackerAvailable, guestImagePath: dir)

        #expect(!report.capable)
        #expect(report.unavailabilityReason?.contains("artifact missing: \(dir)/\(missing)") == true)
    }

    @Test("a directory with a current manifest satisfies the guest image check")
    func directoryCountsAsPresent() throws {
        let dir = try makeGuestImage(capabilities: [])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: dir)

        #expect(report.capable)
    }

    @Test("not capable when Firecracker is unavailable, carrying its reason")
    func notCapableWithoutFirecracker() {
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerUnavailable, guestImagePath: presentPath)

        #expect(!report.capable)
        #expect(report.unavailabilityReason == "/dev/kvm not present")
    }

    @Test("not capable when Firecracker was never probed")
    func notCapableWithoutProbe() {
        let report = SandboxRuntimeProbe.probe(firecracker: nil, guestImagePath: presentPath)

        #expect(!report.capable)
        #expect(report.unavailabilityReason?.contains("not probed") == true)
    }

    @Test("a non-Firecracker report is rejected rather than misread")
    func rejectsWrongHypervisorReport() {
        let qemu = HypervisorSupport(type: .qemu, available: true, accelerated: true)
        let report = SandboxRuntimeProbe.probe(firecracker: qemu, guestImagePath: presentPath)

        #expect(!report.capable)
    }

    @Test("not capable when the guest image path is unconfigured or empty")
    func notCapableWithoutConfiguredPath() {
        let unconfigured = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: nil)
        #expect(!unconfigured.capable)
        #expect(unconfigured.unavailabilityReason?.contains("sandbox_guest_image_path") == true)

        let empty = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: "")
        #expect(!empty.capable)
    }

    @Test("not capable when nothing exists at the guest image path")
    func notCapableWithoutGuestImage() {
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: missingPath)

        #expect(!report.capable)
        #expect(report.unavailabilityReason?.contains(missingPath) == true)
    }

    @Test("a required-but-unusable jailer keeps the capability dark (issue #425)")
    func jailerBlockedGatesOff() {
        // Every other prerequisite is satisfied — the jailer block alone must
        // dominate, because running untrusted workloads unjailed on a host
        // whose operator demanded the jailer is not an option.
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: presentPath,
            jailerBlockedReason: "the agent is not running as root")

        #expect(!report.capable)
        #expect(report.unavailabilityReason?.contains("sandbox_jailer_mode") == true)
        #expect(report.unavailabilityReason?.contains("not running as root") == true)
    }

    // MARK: - Sandbox networking (STR-103)

    /// A guest image directory whose `guest.json` advertises `capabilities`.
    private func makeGuestImage(
        capabilities: [String]?, schemaVersion: Int = 2, arch: String = CPUArchitecture.current.guestImageArch,
        files: [String] = ["vmlinux", "initramfs"]
    ) throws -> String {
        let dir = NSTemporaryDirectory() + "sandbox-probe-guest-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let capabilityField =
            capabilities.map {
                "\"capabilities\": [\($0.map { "\"\($0)\"" }.joined(separator: ", "))],"
            } ?? ""
        let manifest = """
            {
              "schemaVersion": \(schemaVersion),
              "version": "v", "gitSHA": "s",
              \(capabilityField)
              "artifacts": [
                {"arch": "\(arch)", "kernel": "vmlinux", "initramfs": "initramfs", "bootArgs": "console=ttyS0"}
              ]
            }
            """
        try manifest.write(toFile: dir + "/guest.json", atomically: true, encoding: .utf8)
        for file in files { try Data().write(to: URL(fileURLWithPath: dir + "/" + file)) }
        return dir
    }

    private func networkingReport(
        guestImagePath: String, jailsNewSandboxes: Bool = true,
        networkCapability: NetworkCapability? = .overlay
    ) -> SandboxRuntimeProbe.Report {
        SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: guestImagePath,
            jailsNewSandboxes: jailsNewSandboxes, networkCapability: networkCapability)
    }

    @Test("networking is capable with OVN, the jailer, and a network-capable guest image")
    func networkingCapableWithAllThree() throws {
        let dir = try makeGuestImage(capabilities: ["network"])
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = networkingReport(guestImagePath: dir)
        #expect(report.capable)
        #expect(report.networkingCapable)
        #expect(report.networkingUnavailabilityReason == nil)
    }

    @Test("a schema-v1 guest image blocks the sandbox runtime")
    func oldGuestImageBlocksRuntime() throws {
        let dir = try makeGuestImage(capabilities: nil, schemaVersion: 1)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = networkingReport(guestImagePath: dir)
        #expect(!report.capable)
        #expect(!report.networkingCapable)
        #expect(report.unavailabilityReason?.contains("schema version 1") == true)
    }

    @Test("an unreadable manifest blocks the sandbox runtime")
    func unreadableManifestBlocksRuntime() throws {
        let dir = NSTemporaryDirectory() + "sandbox-probe-guest-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "not json".write(toFile: dir + "/guest.json", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = networkingReport(guestImagePath: dir)
        #expect(!report.capable)
        #expect(!report.networkingCapable)
        #expect(report.unavailabilityReason?.contains("manifest is unreadable") == true)
    }

    @Test("user-mode networking blocks a sandbox NIC — there is no user-mode form of one")
    func userModeBlocksNetworking() throws {
        let dir = try makeGuestImage(capabilities: ["network"])
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = networkingReport(guestImagePath: dir, networkCapability: .userMode)
        #expect(report.capable)
        #expect(!report.networkingCapable)
        #expect(report.networkingUnavailabilityReason?.contains("network_mode") == true)
    }

    @Test("an unjailed agent has no namespace to attach a NIC into")
    func unjailedBlocksNetworking() throws {
        let dir = try makeGuestImage(capabilities: ["network"])
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = networkingReport(guestImagePath: dir, jailsNewSandboxes: false)
        #expect(report.capable)
        #expect(!report.networkingCapable)
        #expect(report.networkingUnavailabilityReason?.contains("sandbox_jailer_mode") == true)
    }

    /// Networking is strictly downstream of the runtime: a host that cannot run
    /// sandboxes at all still gets a networking reason, restated rather than
    /// left nil, so an operator reading that line alone is not left guessing.
    @Test("a host with no sandbox runtime reports networking unavailable too")
    func networkingFollowsTheBaseCapability() throws {
        let dir = try makeGuestImage(capabilities: ["network"])
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerUnavailable, guestImagePath: dir,
            jailsNewSandboxes: true, networkCapability: .overlay)
        #expect(!report.capable)
        #expect(!report.networkingCapable)
        #expect(report.networkingUnavailabilityReason?.contains("/dev/kvm not present") == true)
    }

    @Test("networking is off by default, so a caller that asks nothing never over-claims")
    func networkingDefaultsOff() throws {
        let dir = try makeGuestImage(capabilities: [])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let report = SandboxRuntimeProbe.probe(
            firecracker: firecrackerAvailable, guestImagePath: dir)
        #expect(report.capable)
        #expect(!report.networkingCapable)
    }
}
