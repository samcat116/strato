import Foundation
import Testing

@testable import StratoAgentCore

@Suite("The choices a host was set up with")
struct HostSetupOptionsTests {
    /// install.sh derives them too, and its test compares with the same file.
    @Test("On a host from before they were written down, they are worked out as install.sh does")
    func derived() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        let expected = try String(
            contentsOf: HostSetupTestHost.fixtures.appendingPathComponent("host-v0.1.6-choices.conf"), encoding: .utf8)
        #expect(try await HostSetupOptions.read(from: setup.host) == HostSetupOptions(parsing: expected))
    }

    @Test("What a host lacks shows which options left it out")
    func derivedFromWhatIsMissing() async throws {
        var setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.delete(HostSetupPaths.unit("alloy.service"))
        try setup.replace("    admin_socket_path", with: "    # admin_socket_path", in: HostSetupPaths.spireConfig)
        try setup.replace("    trust_bundle_path", with: "    # trust_bundle_path", in: HostSetupPaths.spireConfig)
        try setup.replace(#"network_mode = "ovn""#, with: #"network_mode = "user""#, in: HostSetupPaths.agentConfig)
        try setup.write("user = \"libvirt-qemu\"\n", to: HostSetupPaths.qemuConfig)
        try setup.replace(
            "ExecStart=/usr/local/bin/", with: "ExecStart=/opt/strato/bin/",
            in: HostSetupPaths.unit("spire-agent.service"))
        try setup.replace(
            "samcat116/strato", with: "someone/fork", in: HostSetupPaths.unit(HostSetupPaths.agentUnit))
        setup.packages = ["cephadm"]

        let options = try #require(try await HostSetupOptions.read(from: setup.host))
        #expect(!options.hasTelemetry)
        #expect(options.networkMode == .user)
        #expect(options[.guestIdentity] == "no")
        #expect(options[.trustBundle] == "no")
        #expect(!options.configuresLibvirt)
        #expect(options.binDirectory == "/opt/strato/bin")
        #expect(options[.repository] == "someone/fork")
        #expect(!options.installsPackages)
        #expect(options.isCephClusterHost)

        try setup.delete(HostSetupPaths.unit("spire-agent.service"))
        #expect(try await HostSetupOptions.read(from: setup.host)?.usesSystemd == false)
    }

    @Test("A host that something else set up has none")
    func notInstalled() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.replace("    join_token = ", with: "    # join_token = ", in: HostSetupPaths.spireConfig)
        #expect(try await HostSetupOptions.read(from: setup.host) == nil)
    }

    @Test("Written choices are read, and what a newer release added doesn't matter")
    func parsing() throws {
        let options = try HostSetupOptions(
            parsing: """
                # A comment
                mode = external
                network_mode=user
                telemetry = no
                alloy_version = v1.0.0
                applied_version = v0.1.7
                from_a_newer_release = 1
                """)
        #expect(options.mode == .external)
        #expect(options.networkMode == .user)
        #expect(!options.hasTelemetry)
        #expect(options.installsPackages)
        #expect(options.chosenVersion(of: HostSoftwareCatalog.alloy) == "v1.0.0")
        #expect(options.chosenVersion(of: HostSoftwareCatalog.spireAgent) == nil)
        #expect(options.appliedVersion == "v0.1.7")
    }

    @Test(
        "A choice that can't be understood isn't guessed",
        arguments: [
            ("telemetry = maybe", HostSetupOptions.ReadError.notYesOrNo(key: "telemetry", value: "maybe")),
            ("mode = manual", .unknownValue(key: "mode", value: "manual")),
            ("network_mode = bridge", .unknownValue(key: "network_mode", value: "bridge")),
            ("telemetry", .notASetting("telemetry")),
        ] as [(String, HostSetupOptions.ReadError)])
    func unreadable(text: String, error: HostSetupOptions.ReadError) {
        #expect(throws: error) { try HostSetupOptions(parsing: text) }
    }
}
