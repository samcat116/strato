import Foundation
import Testing

@testable import StratoAgentCore

/// The installer works without the agent, so it has its own copy of each file
/// that both write. These read the real installer.
@Suite("Files that the installer and the agent both write")
struct HostSetupFilesTests {
    private let installer: String

    init() throws {
        installer = try String(
            contentsOf: HostSetupTestHost.repository.appendingPathComponent("deploy/agent/install.sh"),
            encoding: .utf8)
    }

    /// The text that follows `marker` up to `EOF`, with the installer's variables
    /// replaced by their values.
    private func file(after marker: String, _ variables: [String: String] = [:]) throws -> String {
        let command = try #require(installer.range(of: marker))
        let start = try #require(installer.range(of: "\n", range: command.upperBound..<installer.endIndex))
        let end = try #require(installer.range(of: "\nEOF\n", range: start.upperBound..<installer.endIndex))
        var text = String(installer[start.upperBound..<end.lowerBound]) + "\n"
        let paths = [
            "BIN_DIR": "/usr/local/bin", "SPIRE_CONF_DIR": "/etc/spire", "HELPER_CONF_DIR": "/etc/spiffe-helper",
            "ALLOY_BIN": "/usr/local/lib/strato/alloy", "ALLOY_CONF_DIR": "/etc/strato/alloy",
            "ALLOY_DATA_DIR": "/var/lib/strato/alloy", "ALLOY_CERT_DIR": "/var/lib/strato/alloy/certs",
            "ALLOY_HTTP_ADDRESS": "127.0.0.1:12346", "SPIRE_SOCKET": "/var/run/spire/sockets/workload.sock",
            "AGENT_OTLP_ADDRESS": "127.0.0.1:4318",
        ]
        for (name, value) in paths.merging(variables, uniquingKeysWith: { _, new in new }) {
            text = text.replacingOccurrences(of: "${\(name)}", with: value)
                .replacingOccurrences(of: "$\(name)", with: value)
        }
        return text
    }

    @Test("The agent's service")
    func agentUnit() throws {
        let expected = try file(
            after: #"cat > "$UNIT_FILE" <<"#,
            [
                "REPO": "someone/fork",
                "unit_deps": "network-online.target spire-agent.service libvirtd.socket frr.service",
                "unit_wants": "network-online.target libvirtd.socket",
                "unit_requires": "Requires=spire-agent.service",
                "STRATO_AGENT_BIN": "/opt/strato-agent", "CONFIG_FILE": "/etc/strato/config.toml",
                "AGENT_NAME": "hv-01",
            ])
        #expect(
            HostSetupFiles.agentUnit(
                run: "/opt/strato-agent run --config-file /etc/strato/config.toml --agent-id hv-01",
                repository: "someone/fork", libvirtSocket: "libvirtd.socket", usesOVN: true) == expected)
        // The parts of the lists that depend on the host.
        #expect(installer.contains(#"unit_deps="network-online.target spire-agent.service""#))
        #expect(installer.contains(#"[ "$NETWORK_MODE" != "ovn" ] || unit_deps="$unit_deps frr.service""#))
        #expect(
            HostSetupFiles.agentUnit(run: "a", repository: "b", libvirtSocket: nil, usesOVN: false)
                .contains("After=network-online.target spire-agent.service\nWants=network-online.target\n"))
    }

    @Test("The services of the SPIRE agent and telemetry")
    func companionUnits() throws {
        let spire = try file(after: #"cat > "$SPIRE_UNIT_FILE" <<"#, ["BIN_DIR": "/opt/bin"])
        #expect(HostSetupFiles.spireUnit(binDirectory: "/opt/bin") == spire)
        let helper = try file(after: "cat > /etc/systemd/system/spiffe-helper.service <<", ["BIN_DIR": "/opt/bin"])
        #expect(HostSetupFiles.helperUnit(binDirectory: "/opt/bin") == helper)
        let alloy = try file(after: #"cat > "$ALLOY_UNIT_FILE" <<"#)
        #expect(HostSetupFiles.alloyUnit == alloy)
    }

    @Test("The configuration of telemetry")
    func telemetry() throws {
        let helperConfig = try file(after: #"cat > "$HELPER_CONF_DIR/helper.conf" <<"#)
        #expect(HostSetupFiles.helperConfig == helperConfig)
        let receiver = try file(after: "agent_otlp_receiver() {\n  cat <<")
        #expect(HostSetupFiles.alloyAgentReceiver == receiver)
        let config = try file(
            after: #"cat > "$ALLOY_CONF_DIR/config.alloy" <<"#, ["ingest": "https://cp:8443", "agent_name": "hv-01"]
        ).replacingOccurrences(of: "$(agent_otlp_receiver)", with: receiver.trimmingCharacters(in: .newlines))
        #expect(HostSetupFiles.alloyConfig(ingest: "https://cp:8443", agentName: "hv-01") == config)
        let dropIn = try file(after: #"cat > "$dropin" <<"#)
        #expect(HostSetupFiles.agentTelemetryDropIn == dropIn)
    }

    @Test("The versions in Strato's package source are those of the signed set")
    func packageVersions() throws {
        let list = try String(
            contentsOf: HostSetupTestHost.repository.appendingPathComponent("deploy/host-packages/Packages"),
            encoding: .utf8)
        for (name, version) in HostPackageSource.versions {
            for architecture in ["amd64", "arm64"] {
                #expect(
                    list.contains("Package: \(name)\nArchitecture: \(architecture)\nVersion: \(version)\n"),
                    "\(name) for \(architecture)")
            }
            #expect(HostPackageSource.preferences.contains(" \(name)"))
        }
    }

    @Test("What holds back automatic updates, and QEMU's access to Ceph's config")
    func protection() throws {
        let needrestart = try file(after: #"cat > "$NEEDRESTART_CONF_DIR/50-strato.conf" <<"#)
        #expect(HostSetupFiles.needrestart == needrestart)
        let unattendedUpgrades = try file(after: #"cat > "$APT_CONF_DIR/52strato-unattended-upgrades" <<"#)
        #expect(HostSetupFiles.unattendedUpgrades == unattendedUpgrades)
        let directory = HostSetupTestHost.repository.appendingPathComponent("deploy/host-packages")
        for (marker, name, text) in [
            (#"cat > "$APT_SOURCES_DIR/strato.sources" <<"#, "strato.sources", HostPackageSource.sources),
            (#"cat > "$APT_PREFERENCES_DIR/strato" <<"#, "strato.pref", HostPackageSource.preferences),
        ] {
            #expect(try file(after: marker) == text)
            #expect(try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) == text)
        }
        #expect(HostSetupFiles.appArmorRule == "/var/lib/strato/ceph/*/*/ceph.conf r,")
        #expect(installer.contains(#"local rule="$STRATO_STATE_DIR/ceph/*/*/ceph.conf r,""#))
    }
}
