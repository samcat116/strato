import Foundation
import StratoAgentTestSupport

@testable import StratoAgentCore

/// A copy of the files that an installer left on a host, with stand-ins for the
/// programs that are asked about it.
struct HostSetupTestHost {
    let root: String
    var packages: Set<String>
    /// What each program says about its version, by path.
    var versions: [String: String]
    var enabledSockets: Set<String> = ["virtqemud.socket"]
    var defaultNetwork = false

    static let repository = (1...4).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }
    static let fixtures = repository.appendingPathComponent("deploy/agent/tests/fixtures")

    /// A host that v0.1.6's installer set up with telemetry, guest identity and a
    /// trust bundle.
    init() throws {
        root = try makeTempDir(prefix: "host-setup") + "/root"
        try FileManager.default.copyItem(
            atPath: Self.fixtures.appendingPathComponent("host-v0.1.6").path, toPath: root)
        packages = Set(
            HostSoftwareCatalog.packages(when: [.base, .ovn, .telemetry], on: .x86_64).map(\.name))
        versions = [
            "/usr/local/bin/spire-agent": "1.16.1", "/usr/local/bin/coredns": "CoreDNS-1.12.0\nlinux/amd64, go1.23.3",
            "/usr/local/bin/spiffe-helper": "0.11.0",
        ]
        try write("", to: "/usr/bin/apt-get")
        try write("", to: HostSetupPaths.appArmorAbstraction)
        try write("bgpd=yes\nbfdd=yes\nvrrpd=yes\n", to: "/etc/frr/daemons")
    }

    func remove() { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }

    func write(_ text: String, to path: String) throws {
        let file = root + path
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: file, atomically: true, encoding: .utf8)
    }

    func text(_ path: String) throws -> String { try String(contentsOfFile: root + path, encoding: .utf8) }

    func delete(_ path: String) throws { try FileManager.default.removeItem(atPath: root + path) }

    func replace(_ old: String, with new: String, in path: String) throws {
        try write(try text(path).replacingOccurrences(of: old, with: new), to: path)
    }

    /// Makes it what today's installer leaves behind.
    mutating func bringUpToDate() throws {
        try write(HostSetupFiles.needrestart, to: HostSetupPaths.needrestart)
        try write(HostSetupFiles.unattendedUpgrades, to: HostSetupPaths.unattendedUpgrades)
        try write(HostSetupFiles.appArmorRule + "\n", to: HostSetupPaths.localAppArmorAbstraction)
        try write(
            HostSetupFiles.agentUnit(
                run: "/usr/local/bin/strato-agent run --config-file /etc/strato/config.toml --agent-id hv-01",
                repository: "samcat116/strato", libvirtSocket: "virtqemud.socket", usesOVN: true),
            to: HostSetupPaths.unit("strato-agent.service"))
        try write(HostSetupFiles.helperConfig, to: HostSetupPaths.helperConfig)
        try write(HostSetupFiles.alloyUnit, to: HostSetupPaths.unit("strato-alloy.service"))
        try write(try text(HostSetupPaths.oldAlloyConfig), to: HostSetupPaths.alloyConfig)
        try delete(HostSetupPaths.oldAlloyConfig)
        try delete(HostSetupPaths.unit("alloy.service"))
        versions[HostSetupPaths.alloy] = "alloy, version v1.17.1 (branch: HEAD, revision: 0123456)"
    }

    var host: HostSetupHost {
        HostSetupHost(root: root) { [packages, versions, enabledSockets, defaultNetwork] executable, arguments in
            switch executable {
            case "/usr/bin/dpkg-query":
                // As Ubuntu 26.04 has it.
                return packages.map {
                    $0 == "libglib2.0-0"
                        ? "installed\tlibglib2.0-0t64\tlibgio-2.0-0 (= 2.86), libglib2.0-0 (= 2.86)"
                        : "installed\t\($0)\t"
                }.joined(separator: "\n") + "\nconfig-files\tremoved-package\t\n"
            case "/usr/bin/systemctl":
                let isEnabled = enabledSockets.contains(arguments[1])
                return arguments[1] == "virtqemud.socket"
                    ? "LoadState=loaded\nUnitFileState=\(isEnabled ? "enabled" : "disabled")\n"
                    : "LoadState=not-found\nUnitFileState=\n"
            case "/usr/bin/virsh":
                return "Name:           default\nActive:         no\nAutostart:      \(defaultNetwork ? "yes" : "no")\n"
            default:
                return versions[executable]
            }
        }
    }
}
