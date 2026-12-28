import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("What a host does for Ceph")
struct CephClusterHostTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-\(UUID())").path
    private let commands = RecordingExecutor()
    private let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph-cluster"

    private var host: CephClusterHost {
        CephClusterHost(
            prerequisites: CephHostPrerequisites(installMode: .supervisedBinary), executor: commands,
            tunnelAddress: { "10.0.0.1" }, root: root)
    }

    // MARK: SSH

    @Test("The orchestrator's key joins the keys that are there, and a new one replaces it")
    func authorizedKeys() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = root + "/root/.ssh/authorized_keys"
        try await host.authorizeOrchestrator(key: key)
        #expect(try await host.authorizedOrchestratorKey() == key)
        #expect(try mode(root + "/root/.ssh") == 0o700)
        #expect(try mode(path) == 0o600)

        let mine = "ssh-rsa AAAAB3 me@laptop\n"
        try (mine + String(contentsOfFile: path, encoding: .utf8) + "# mine too\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        try await host.authorizeOrchestrator(key: "ssh-ed25519 BBBB new")
        #expect(
            try String(contentsOfFile: path, encoding: .utf8) == """
                \(mine)\(OrchestratorKeyFile.begin)
                ssh-ed25519 BBBB new
                \(OrchestratorKeyFile.end)
                # mine too

                """)

        try await host.revokeOrchestrator()
        #expect(try await host.authorizedOrchestratorKey() == nil)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == mine + "# mine too\n")
    }

    @Test("A key without a line break before it and a block without its end stay intact")
    func damagedFile() {
        #expect(
            OrchestratorKeyFile.setting(key, in: "ssh-rsa AAAA me")
                == "ssh-rsa AAAA me\n\(OrchestratorKeyFile.begin)\n\(key)\n\(OrchestratorKeyFile.end)\n")
        let torn = "\(OrchestratorKeyFile.begin)\nssh-rsa OLD old\nssh-rsa AAAA me\n"
        #expect(
            OrchestratorKeyFile.setting(key, in: torn)
                == "\(OrchestratorKeyFile.begin)\n\(key)\n\(OrchestratorKeyFile.end)\nssh-rsa AAAA me\n")
    }

    private func mode(_ path: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    // MARK: cephadm

    @Test("The record of an attempt survives, and goes when it is over")
    func record() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(try await host.bootstrapRecord() == nil)
        let record = CephBootstrapRecord(clusterID: "c", fsid: "f", state: .creating)
        try await host.save(record)
        #expect(try await host.bootstrapRecord() == record)
        try await host.save(nil)
        try await host.save(nil)
        #expect(try await host.bootstrapRecord() == nil)
    }

    @Test("Only directories named like a cluster count as one")
    func localClusters() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(try await host.localClusters().isEmpty)
        let fsid = UUID().uuidString.lowercased()
        for name in [fsid, "bootstrap-osd", "crash"] {
            try FileManager.default.createDirectory(
                atPath: "\(root)/var/lib/ceph/\(name)", withIntermediateDirectories: true)
        }
        #expect(try await host.localClusters() == [fsid])
    }

    @Test("The cluster is created with the FSID, address and image that were asked for")
    func bootstrap() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await host.bootstrap(
            CephBootstrapPlan(fsid: "f", image: "ceph:v20", address: "10.0.0.1", clusterNetwork: "10.1.0.0/24"))
        let arguments = try #require(commands.calls.first)
        #expect(arguments.starts(with: ["--image", "ceph:v20", "bootstrap", "--fsid", "f"]))
        #expect(arguments.contains("[v2:10.0.0.1:3300]"))
        #expect(arguments.suffix(2) == ["--cluster-network", "10.1.0.0/24"])
        // cephadm fails on a host with Podman when it is given that.
        #expect(!arguments.contains("--skip-prepare-host"))
    }

    @Test("What cephadm's containers print, which can be keys, stays out of the journal")
    func quietContainers() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try await host.read([["ceph", "status"]], fsid: "f")
        let path = try #require(commands.environments.last?["CONTAINERS_CONF_OVERRIDE"])
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "[containers]\nlog_driver = \"none\"\n")
        try await host.pullImage("ceph:v20")
        #expect(commands.environments.last == ["CONTAINERS_CONF_OVERRIDE": path])
        _ = try await host.isBootstrapRunning(fsid: "f")
        #expect(commands.environments.last == [:])
    }

    @Test("A command's own variables join the ones that the agent has")
    func environment() async throws {
        let result = try await NodeDependencyCommandExecutor().execute(
            BoundedHostCommand(
                executable: "/bin/sh", arguments: ["-c", "printf %s \"$STRATO_TEST:${PATH:+inherited}\""],
                environment: ["STRATO_TEST": "own"]))
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "own:inherited")
    }

    @Test("A failure keeps what went wrong and leaves out keys")
    func failure() async throws {
        commands.result = ProcessResult(
            terminationStatus: 1, standardOutput: Data(),
            standardError: Data(
                """
                Verifying podman|docker is present...
                Error: bad keyring key = AQDZ6m1nAAAAABAA0yq3cFqZ1o0Z8sYk2b8c5g==
                Traceback (most recent call last):
                ERROR: Cannot bind to IP 10.0.0.1 port 3300

                """.utf8))
        await #expect(
            throws: CephClusterError.commandFailed(
                "ceph status failed: Error: bad keyring key = ***; ERROR: Cannot bind to IP 10.0.0.1 port 3300")
        ) {
            try await host.read([["ceph", "status", "--format", "json"]], fsid: "f")
        }
    }

    // MARK: Address

    @Test(
        "The network comes from the card that has the address",
        arguments: [
            ("10.0.0.7", "10.0.0.0/24"), ("fd00:1::7", "fd00:1::/64"), ("10.9.9.9", nil),
        ] as [(String, String?)])
    func address(ip: String, network: String?) {
        let links = Data(
            """
            [{"ifname":"lo","addr_info":[{"local":"127.0.0.1","prefixlen":8}]},{"ifname":"br-ex"},
            {"ifname":"eth0","addr_info":[{"local":"10.0.0.7","prefixlen":24},{"local":"fd00:1::7","prefixlen":64}]}]
            """.utf8)
        #expect(CephClusterHost.address(ip, inLinks: links)?.network == network)
    }

    // MARK: What Ceph prints

    @Test(
        "Capacity checks reach admission whether muted or not",
        arguments: ["OSD_NEARFULL", "OSD_BACKFILLFULL", "OSD_FULL"], [true, false])
    func capacityChecks(code: String, muted: Bool) throws {
        let sample = String(decoding: CephSamples.status, as: UTF8.self)
            .replacingOccurrences(of: "OSD_NEARFULL", with: code)
            .replacingOccurrences(of: #""muted":true"#, with: #""muted":\#(muted)"#)
        let status = try CephOutput.status(Data(sample.utf8))
        #expect(status.checks.values.contains { $0.code == code })
    }

    @Test("Ceph's status keeps what matters, without what an operator muted unless it stops new volumes")
    func status() throws {
        let status = try CephOutput.status(CephSamples.status)
        #expect(status.health == .warning)
        #expect(
            status.checks.values == [
                CephHealthCheck(code: "OSD_DOWN", severity: .error, summary: "1 osds down"),
                CephHealthCheck(code: "OSD_NEARFULL", severity: .warning, summary: "1 nearfull osd(s)"),
            ])
        #expect(status.monCount == 3)
        #expect(status.monQuorumCount == 1)
        #expect([status.osdCount, status.osdUpCount, status.osdInCount] == [4, 3, 2])
        #expect(status.capacityBytes == 1000)
        #expect(status.usedBytes == 100)
        #expect(try CephOutput.mutedChecks(CephSamples.status) == ["MUTED"])
        #expect(try CephOutput.hasManager(CephSamples.status))
        #expect(try CephOutput.isDataAvailable(CephSamples.status))
        #expect(
            status.recovery
                == ObservedCephRecovery(totalCopies: 24, missingCopies: 8, misplacedCopies: 0, bytesPerSecond: 2048))
        #expect(throws: CephClusterError.self) { try CephOutput.status(Data("{}".utf8)) }
    }

    @Test("A disk's daemon is reported with its host and disk, also one that never started")
    func osds() throws {
        let osds = try CephOutput.osds(usage: CephSamples.osdUsage, metadata: CephSamples.osdMetadata, starting: [])
        #expect(
            osds == [
                ObservedCephOsd(
                    id: 0, hostname: "node-1", devicePath: "/dev/vdb", deviceId: "QEMU_HARDDISK_disk-1", isUp: true,
                    isIn: true, capacityBytes: 12_884_901_888, usedBytes: 27_660_288),
                ObservedCephOsd(id: 1, isUp: false, isIn: false, capacityBytes: 0, usedBytes: 0),
            ])
    }

    @Test("An OSD is starting until it has been up, also one with the number of a destroyed one")
    func startingOSDs() throws {
        let map = Data(
            """
            {"epoch":9,"osds":[{"osd":0,"uuid":"a","up":1,"in":1,"state":["exists","up"]},
            {"osd":1,"up":0,"in":1,"state":["exists","new"]},{"osd":2,"up":0,"in":0,"state":["destroyed","exists"]},
            {"osd":3,"up":1,"in":0,"state":["exists","new","up"]}]}
            """.utf8)
        #expect(try CephOutput.startingOsds(map) == [1])
    }

    // MARK: Commands

    @Test("Several commands share a container, and each gets its own output back")
    func reading() async throws {
        commands.answer = { arguments in
            let script = arguments.last ?? ""
            let separator = script.split(separator: "printf %s '").last?.split(separator: "'").first ?? ""
            return Data("one\n\(separator)two".utf8)
        }
        let output = try await host.read([["ceph", "status"], ["rbd", "ls", "--pool", "it's"]], fsid: "f")
        #expect(output.map { String(decoding: $0, as: UTF8.self) } == ["one\n", "two"])
        let arguments = try #require(commands.calls.last)
        #expect(arguments.prefix(6) == ["shell", "--fsid", "f", "--", "sh", "-c"])
        #expect(arguments.last?.hasPrefix("'ceph' '--connect-timeout' '20' 'status' && ") == true)
        #expect(arguments.last?.hasSuffix(" && 'rbd' 'ls' '--pool' 'it'\\''s'") == true)
    }

    @Test("A command's input is in a file that only root can read, and only while it runs")
    func input() async throws {
        let file = root + "/var/lib/strato/ceph-cluster/input"
        let seen = Mutex<(text: String?, mode: Int?)>((nil, nil))
        commands.answer = { _ in
            let mode = try? FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int
            seen.withLock { $0 = (try? String(contentsOfFile: file, encoding: .utf8), mode) }
            return Data()
        }
        try await host.change(["ceph", "auth", "import", "-i", "/mnt/input"], input: "secret", fsid: "f")
        #expect(seen.withLock(\.text) == "secret")
        #expect(seen.withLock(\.mode) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: file))
        let arguments = try #require(commands.calls.last)
        #expect(arguments.starts(with: ["shell", "--fsid", "f", "--mount", "\(file):/mnt/input", "--", "ceph"]))
        #expect(!arguments.joined().contains("secret"))
    }

    // MARK: Prerequisites

    private func problems(
        without missing: Set<String> = [], stopped: Set<String> = [], ssh: String = "port 22\n",
        mode: AgentInstallMode = .supervisedBinary
    ) async -> [String] {
        commands.result = ProcessResult(terminationStatus: 0, standardOutput: Data(ssh.utf8), standardError: Data())
        return await CephHostPrerequisites(
            systemd: FakeUnits(stopped: stopped), executor: commands, isExecutable: { !missing.contains($0) },
            installMode: mode, root: root
        ).problems()
    }

    @Test("A complete host has no problem, and either container engine will do")
    func completeHost() async {
        #expect(await problems() == [])
        #expect(await problems(without: ["/usr/bin/podman"]) == [])
    }

    @Test("Each missing piece is named")
    func incompleteHost() async {
        #expect(
            await problems(without: ["/usr/bin/podman", "/usr/bin/docker", "/usr/sbin/cephadm"])
                == ["Podman or Docker is not installed", "cephadm is not installed"])
        #expect(await problems(stopped: ["chrony.service"]).count == 1)
        #expect(await problems(stopped: ["ssh.service"]) == ["the SSH server doesn't run"])
    }

    @Test(
        "An SSH server that would refuse the orchestrator is a problem",
        arguments: [
            ("permitrootlogin no\nport 22", 1), ("permitrootlogin without-password\nport 22", 0),
            ("permitrootlogin yes\nport 22\nauthorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2", 0),
            ("permitrootlogin yes\nport 22\nauthorizedkeysfile /etc/ssh/keys/%u", 1),
            ("pubkeyauthentication no\nport 2222", 2), ("port 22\nport 2222", 0), ("", 0),
        ])
    func sshSettings(settings: String, count: Int) async {
        #expect(await problems(ssh: settings).count == count)
    }

    @Test("Directories that others can write to are a problem while the SSH server looks at them")
    func strictModes() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = root + "/root/.ssh"
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #expect(await problems() == [])
        for path in [directory, root + "/root"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: path)
            #expect(await problems().count == 1)
            #expect(await problems(ssh: "port 22\nstrictmodes no").isEmpty)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
    }

    @Test("A host without a cluster reports what it lacks without being unhealthy")
    func dependency() async throws {
        func observation(isNeeded: Bool) async throws -> NodeDependencyObservation {
            let manager = try NodeDependencyManager(
                modules: [
                    CephClusterDependencyModule(
                        version: { nil }, problems: { ["cephadm is not installed"] }, isNeeded: { isNeeded })
                ], logger: Logger(label: "test"))
            // One failure alone doesn't count yet.
            _ = await manager.refresh()
            return try #require(await manager.refresh().first)
        }
        let idle = try await observation(isNeeded: false)
        #expect(idle.functionalState != .unhealthy)
        #expect(idle.reason.message == "cephadm is not installed")
        let needed = try await observation(isNeeded: true)
        #expect(needed.functionalState == .unhealthy)
    }
}

final class RecordingExecutor: NodeDependencyCommandExecuting {
    private let state = Mutex(
        (
            calls: [[String]](), environments: [[String: String]](),
            result: ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data()),
            answer: Optional<@Sendable ([String]) -> Data>.none
        )
    )
    /// Called with a command's arguments, for what it prints.
    var answer: (@Sendable ([String]) -> Data)? {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }
    var calls: [[String]] { state.withLock { $0.calls } }
    var environments: [[String: String]] { state.withLock { $0.environments } }
    var result: ProcessResult {
        get { state.withLock { $0.result } }
        set { state.withLock { $0.result = newValue } }
    }

    func execute(_ command: BoundedHostCommand) async throws -> ProcessResult {
        let (result, answer) = state.withLock {
            $0.calls.append(command.arguments)
            $0.environments.append(command.environment)
            return ($0.result, $0.answer)
        }
        guard let answer else { return result }
        return ProcessResult(terminationStatus: 0, standardOutput: answer(command.arguments), standardError: Data())
    }
}

/// Every unit runs but those named and their aliases.
private struct FakeUnits: SystemdControlling {
    let stopped: Set<String>

    func inspect(unit: String) async -> SystemdUnitObservation {
        SystemdUnitObservation(
            name: unit, loadState: "loaded", activeState: stopped.contains(unit) ? "inactive" : "active",
            subState: "", unitFileState: "enabled")
    }

    func discoverFirst(units: [String]) async -> SystemdUnitObservation {
        await inspect(unit: units[0])
    }
}
