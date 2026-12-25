import Foundation
import StratoShared

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What cephadm needs of a host before it can run Ceph's daemons there: systemd,
/// a container engine, LVM2, Python, a synchronized clock, and an SSH server
/// that lets the cluster's orchestrator in as root (STR-157).
public struct CephHostPrerequisites: Sendable {
    public static let cephadm = "/usr/sbin/cephadm"
    static let engines = ["/usr/bin/podman", "/usr/bin/docker"]
    static let lvcreate = "/usr/sbin/lvcreate"
    static let python = "/usr/bin/python3"
    static let sshd = "/usr/sbin/sshd"
    /// The units that cephadm itself accepts as proof of a synchronized clock.
    static let timeUnits = [
        "chrony.service", "chronyd.service", "systemd-timesyncd.service", "ntpd.service", "ntp.service",
        "ntpsec.service", "openntpd.service",
    ]
    static let sshUnits = ["ssh.service", "sshd.service", "ssh.socket"]

    private let systemd: any SystemdControlling
    private let executor: any NodeDependencyCommandExecuting
    private let isExecutable: @Sendable (String) -> Bool
    /// Whether the agent runs in a container, where the host's own programs and
    /// services are out of reach.
    private let isContainer: Bool
    /// Prefix of the paths whose permissions matter, for tests.
    private let root: String

    public init(
        systemd: any SystemdControlling = SystemdHostAdapter(),
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor(),
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        installMode: AgentInstallMode, root: String = ""
    ) {
        self.systemd = systemd
        self.executor = executor
        self.isExecutable = isExecutable
        self.isContainer = installMode.isContainer
        self.root = root
    }

    /// What is missing, for the person who has to add it.
    public func problems() async -> [String] {
        guard !isContainer else { return ["the agent runs in a container, and cephadm needs the host itself"] }
        var problems: [String] = []
        if !Self.engines.contains(where: isExecutable) { problems.append("Podman or Docker is not installed") }
        let programs = [
            (Self.cephadm, "cephadm"), (Self.lvcreate, "LVM2 (the lvm2 package)"), (Self.python, "Python 3"),
        ]
        for (path, name) in programs where !isExecutable(path) { problems.append("\(name) is not installed") }

        let time = await systemd.discoverFirst(units: Self.timeUnits)
        switch time.supervisorState {
        case .active, .activating, .unknown: break
        default: problems.append("no time service such as chrony runs, and Ceph's monitors need synchronized clocks")
        }
        problems += await sshProblems()
        return problems
    }

    private func sshProblems() async -> [String] {
        guard isExecutable(Self.sshd) else { return ["the OpenSSH server is not installed"] }
        switch await systemd.discoverFirst(units: Self.sshUnits).supervisorState {
        case .active, .activating, .unknown: break
        default: return ["the SSH server doesn't run"]
        }
        // It refuses to print its settings on some hosts, for example before its
        // first connection. The orchestrator's own error tells more than a guess.
        guard
            let command = try? BoundedHostCommand(executable: Self.sshd, arguments: ["-T"], outputLimitBytes: 1 << 18),
            let result = try? await executor.execute(command), result.terminationStatus == 0
        else { return [] }
        let settings = String(decoding: result.standardOutput, as: UTF8.self)
        var problems = Self.problems(inSSHSettings: settings)
        if !settings.split(whereSeparator: \.isNewline).contains("strictmodes no"), let path = looseDirectory() {
            problems.append("others than root can change \(path), so the SSH server ignores root's keys")
        }
        return problems
    }

    /// The directory for which sshd's `StrictModes` refuses root's keys: one between
    /// the keys and root's home that somebody else owns or can write to. The file
    /// itself doesn't count, because the agent replaces it.
    private func looseDirectory() -> String? {
        func resolved(_ path: String) -> URL { URL(fileURLWithPath: root + path).resolvingSymlinksInPath() }
        let home = resolved("/root").path
        var directory = resolved(CephClusterHost.authorizedKeysPath).deletingLastPathComponent()
        while true {
            // A missing one is created with the right permissions.
            if let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
                let mode = attributes[.posixPermissions] as? Int, let owner = attributes[.ownerAccountID] as? Int,
                mode & 0o022 != 0 || (owner != 0 && owner != Int(geteuid()))
            {
                return directory.path
            }
            guard directory.path != home, directory.path != "/" else { return nil }
            directory.deleteLastPathComponent()
        }
    }

    /// Judges `sshd -T`, which prints one setting per line in lower case.
    static func problems(inSSHSettings text: String) -> [String] {
        var settings: [Substring: [Substring]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ", maxSplits: 1)
            if words.count == 2 { settings[words[0], default: []].append(words[1]) }
        }
        var problems: [String] = []
        if let root = settings["permitrootlogin"]?.first, ["no", "forced-commands-only"].contains(root) {
            problems.append("the SSH server doesn't let root in with a key (PermitRootLogin \(root))")
        }
        if settings["pubkeyauthentication"]?.first == "no" {
            problems.append("the SSH server doesn't accept keys (PubkeyAuthentication no)")
        }
        // Where the agent puts the orchestrator's key.
        if let files = settings["authorizedkeysfile"]?.first,
            files.split(separator: " ").allSatisfy({
                ![".ssh/authorized_keys", "%h/.ssh/authorized_keys", CephClusterHost.authorizedKeysPath]
                    .contains(String($0))
            })
        {
            problems.append(
                "the SSH server doesn't read \(CephClusterHost.authorizedKeysPath) (AuthorizedKeysFile \(files))")
        }
        if let ports = settings["port"], !ports.contains("22") {
            problems.append("the SSH server isn't on port 22, where Ceph's orchestrator looks for it")
        }
        return problems
    }
}

/// Reports whether this host can run the daemons of a Ceph cluster that Strato
/// manages. A host whose site has no such cluster isn't expected to.
public struct CephClusterDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.cephCluster
    public let role = NodeDependencyRole.storage
    public let affectedCapabilities = [NodeCapability.cephClusterHost]

    private let version: @Sendable () async -> String?
    private let problems: @Sendable () async -> [String]
    private let isNeeded: @Sendable () async -> Bool

    public init(
        version: @escaping @Sendable () async -> String?, problems: @escaping @Sendable () async -> [String],
        isNeeded: @escaping @Sendable () async -> Bool
    ) {
        self.version = version
        self.problems = problems
        self.isNeeded = isNeeded
    }

    public func inspect() async -> NodeDependencyInspection {
        let problems = await problems()
        let installed = await version()
        return NodeDependencyInspection(
            supervisorState: .notApplicable, installedVersion: installed, compatibility: .compatible,
            functionalState: problems.isEmpty ? .healthy : .unhealthy,
            reason: problems.isEmpty
                ? nil
                : .init(
                    // Ubuntu's cephadm doesn't know its own version.
                    code: problems.contains { $0.hasSuffix("not installed") } ? .missingBinary : .functionalProbeFailed,
                    message: problems.joined(separator: "; ")),
            isNeeded: await isNeeded())
    }
}
