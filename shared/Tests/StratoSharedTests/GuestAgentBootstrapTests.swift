import Foundation
import Testing
@testable import StratoShared

@Suite("Guest daemon bootstrap artifact installation")
struct GuestAgentBootstrapTests {
    @Test func bootstrapRequiresTheCapabilityBearingRelease() {
        #expect(GuestAgentBootstrap.defaultRelease == "v0.1.3")
        let script = GuestAgentBootstrap.installScript()
        #expect(script.contains("python3 - 'v0.1.3'"))
    }

    @Test(arguments: [
        ("strato-guest-agent", GuestAgentBootstrap.installScript()),
        ("strato-guest-identity", GuestIdentityBootstrap.installScript()),
    ])
    func executesInstallerFailuresAndArchitectureSelection(daemon: String, installScript: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("strato-bootstrap-\(UUID()).sh")
        defer { try? FileManager.default.removeItem(at: script) }
        try installScript.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3",
            root.appendingPathComponent("scripts/tests/test-guest-daemon-bootstrap.py").path,
            script.path,
            daemon,
        ]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func identityInstallerCarriesNoCredentialAndRefusesAShellInjection() {
        let script = GuestIdentityBootstrap.installScript()
        for marker in ["PRIVATE KEY", "CERTIFICATE", "spiffe://", "token"] {
            #expect(!script.localizedCaseInsensitiveContains(marker))
        }
        let refused = GuestIdentityBootstrap.installScript(release: "v1'; reboot; '")
        #expect(!refused.contains("reboot") && refused.contains("exit 1"))
    }

    @Test func optionalBootstrapAndObservationDecodeForOlderPeers() throws {
        let metadata = InstanceMetadata(instanceId: UUID(), projectId: UUID(), serviceEnabled: true)
        let data = try JSONEncoder().encode(metadata)
        #expect(try JSONDecoder().decode(InstanceMetadata.self, from: data)._jsonGuestAgentRelease == nil)
        let observation = ObservedVMState(vmId: UUID(), status: .running, observedGeneration: 1)
        #expect(try throughProtobuf(observation).hasGuestAgentObservation == false)
    }
}
