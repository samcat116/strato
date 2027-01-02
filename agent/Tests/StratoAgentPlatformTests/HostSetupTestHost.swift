import Foundation
import NIOConcurrencyHelpers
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
    var pausedDomains = ""
    var libvirtVersion = "11.6.0"
    /// What `apt-get --simulate` prints, or nil when it fails.
    var aptPlan: String? = "Inst swtpm (0.10 Ubuntu:26.04 [amd64])\n"
    /// The users that files belong to, by path. Root has the others.
    var owners: [String: Int] = [:]
    private let state = NIOLockedValueBox(State())

    private struct State {
        var commands: [String] = []
        var failing: [String] = []
        var broken: Set<String> = []
        var newPackages: Set<String> = []
        var replacesReleases = false
    }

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
            "/usr/local/bin/tayga": "TAYGA version 0.9.7",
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
        HostSetupHost(
            root: root, output: { [self] in await output($0, $1) }, run: { [self] in try await run($0, $1) },
            download: { [self] in try await download($0, to: $1) }, sha256: { [self] in try sha256($0) },
            owner: { [root, owners] path in owners[String(path.dropFirst(root.count))] ?? 0 })
    }

    /// The checksum of the real release for the made up one, unless somebody
    /// replaced that.
    private func sha256(_ path: String) throws -> String {
        let name = (path as NSString).lastPathComponent
        let assets = [
            HostSoftwareCatalog.tayga, HostSoftwareCatalog.coredns, HostSoftwareCatalog.alloy,
            HostSoftwareCatalog.spireAgent, HostSoftwareCatalog.firecracker,
        ]
        .flatMap { $0.release?.assets ?? [] }
        guard !state.withLockedValue({ $0.replacesReleases }),
            let digest = assets.first(where: { $0.name == name })?.checksum.sha256
        else { return try FileHashing.sha256Hex(ofFileAt: path) }
        return digest
    }

    /// Somebody replaced the releases, and the checksums beside them too.
    func replaceReleases() { state.withLockedValue { $0.replacesReleases = true } }

    /// What the stand-in programs did, apart from unpacking.
    var commands: [String] { state.withLockedValue { $0.commands } }
    func forgetCommands() { state.withLockedValue { $0.commands = [] } }

    /// The commands that fail, each one by its end.
    func fail(_ commands: String...) { state.withLockedValue { $0.failing = commands } }

    /// The services that don't work, whatever is done with them.
    func breakServices(_ units: String...) { state.withLockedValue { $0.broken = Set(units) } }

    private func output(_ executable: String, _ arguments: [String]) async -> String? {
        switch executable {
        case "/usr/bin/dpkg-query":
            // As Ubuntu 26.04 has it.
            return packages.union(state.withLockedValue { $0.newPackages }).map {
                $0 == "libglib2.0-0"
                    ? "installed\tlibglib2.0-0t64\tlibgio-2.0-0 (= 2.86), libglib2.0-0 (= 2.86)"
                    : "installed\t\($0)\t"
            }.joined(separator: "\n") + "\nconfig-files\tremoved-package\t\n"
        case "/usr/bin/apt-get":
            return aptPlan
        case "/usr/bin/systemctl":
            if arguments.last == "--property=ActiveState" {
                return
                    "ActiveState=\(state.withLockedValue { $0.broken.contains(arguments[1]) } ? "activating" : "active")\n"
            }
            let isEnabled = enabledSockets.contains(arguments[1])
            return arguments[1] == "virtqemud.socket"
                ? "LoadState=loaded\nUnitFileState=\(isEnabled ? "enabled" : "disabled")\n"
                : "LoadState=not-found\nUnitFileState=\n"
        case "/usr/bin/virsh":
            if arguments.contains("version") {
                return "Compiled against library: libvirt 99.0.0\nRunning against daemon: \(libvirtVersion)\n"
            }
            return arguments.contains("list")
                ? (arguments.contains("--state-running") ? "\n" : pausedDomains)
                : "Name:           default\nActive:         yes\nAutostart:      \(defaultNetwork ? "yes" : "no")\n"
        default:
            if arguments.first == "healthcheck" {
                return state.withLockedValue { $0.broken.contains("spire-agent.service") } ? nil : "Agent is healthy.\n"
            }
            // A program that was installed or unpacked, or else one that was there.
            for path in [root + executable, executable] where FileManager.default.isExecutableFile(atPath: path) {
                guard path.hasPrefix(root) else { continue }
                return try? await ProcessRunner.run(executableURL: URL(fileURLWithPath: path), arguments: arguments)
                    .combinedOutput
            }
            return versions[executable]
        }
    }

    private func run(_ executable: String, _ arguments: [String]) async throws {
        if executable == "/usr/bin/tar" {
            let result = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: executable), arguments: arguments)
            guard result.terminationStatus == 0 else {
                throw HostCommandFailure(command: "tar", output: result.combinedOutput)
            }
            return
        }
        if executable == "/usr/bin/unzip" {
            // unzip -o -q <archive> <member> -d <directory>
            try FileManager.default.copyItem(atPath: arguments[2], toPath: "\(arguments[5])/\(arguments[3])")
            return
        }
        let command = ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
        let fails = state.withLockedValue { state in
            state.commands.append(command)
            return state.failing.contains(where: command.hasSuffix)
        }
        if fails { throw HostCommandFailure(command: command, output: "it doesn't work") }
        if executable == "/usr/bin/apt-get", let install = arguments.firstIndex(of: "install") {
            state.withLockedValue { $0.newPackages.formUnion(arguments[install...]) }
        }
    }

    /// Makes a release up: a script that says the version, in the archive that
    /// the real release has, and its checksum.
    private func download(_ url: URL, to path: String) async throws {
        let (name, releases) = (url.lastPathComponent, (root as NSString).deletingLastPathComponent + "/releases")
        let files = FileManager.default
        guard !name.contains("sha256"), name != "SHA256SUMS" else {
            let archives = try files.contentsOfDirectory(atPath: releases)
            let sums = try archives.map { "\(try FileHashing.sha256Hex(ofFileAt: "\(releases)/\($0)"))  \($0)" }
            return try sums.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        let version = url.deletingLastPathComponent().lastPathComponent
        let members =
            if name.hasPrefix("firecracker") {
                ["firecracker", "jailer"].map { "release-\(version)-x86_64/\($0)-\(version)-x86_64" }
            } else if name.hasPrefix("spire") {
                ["spire-\(version.dropFirst())/bin/spire-agent"]
            } else {
                [String(name.prefix { $0 != "_" })]
            }
        let build = try makeTempDir(prefix: "release")
        defer { try? files.removeItem(atPath: build) }
        for program in members.map({ "\(build)/\($0)" }) {
            try files.createDirectory(
                atPath: (program as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try installScript("#!/bin/sh\necho \(version)\n", at: program)
        }
        try? files.createDirectory(atPath: releases, withIntermediateDirectories: true)
        try? files.removeItem(atPath: "\(releases)/\(name)")
        if name.hasSuffix(".zip") || name.hasPrefix("tayga-") {
            try files.copyItem(atPath: "\(build)/\(members[0])", toPath: "\(releases)/\(name)")
        } else {
            #if os(Linux)
            // As Firecracker's releases have it.
            let owner = ["--owner=14133424", "--group=100", "--numeric-owner"]
            #else
            let owner: [String] = []
            #endif
            try await run("/usr/bin/tar", owner + ["-czf", "\(releases)/\(name)", "-C", build] + members)
        }
        try files.copyItem(atPath: "\(releases)/\(name)", toPath: path)
    }
}
