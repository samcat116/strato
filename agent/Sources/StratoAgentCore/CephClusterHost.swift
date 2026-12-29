import Foundation
import Logging
import StratoShared

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The real host behind `CephClusterReconciler`.
public struct CephClusterHost: CephClusterHosting {
    static let dataDirectory = "/var/lib/ceph"
    static let configPath = "/etc/ceph/ceph.conf"
    static let stateDirectory = "/var/lib/strato/ceph-cluster"
    static let authorizedKeysPath = "/root/.ssh/authorized_keys"
    /// Where a command finds its input, inside its container.
    static let inputPath = "/mnt/input"
    private static let ip =
        ["/usr/sbin/ip", "/usr/bin/ip"].first(where: FileManager.default.isExecutableFile(atPath:)) ?? "/sbin/ip"
    private static let pgrep = "/usr/bin/pgrep"

    private let executor: any NodeDependencyCommandExecuting
    private let prerequisites: CephHostPrerequisites
    private let tunnelAddress: @Sendable () async -> String?
    /// Prefix of every path the agent reads and writes, for tests.
    private let root: String

    /// - Parameter tunnelAddress: The address of the host's overlay tunnels,
    ///   which every host of the site can reach. Nil without an overlay.
    public init(
        prerequisites: CephHostPrerequisites,
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor(),
        tunnelAddress: @escaping @Sendable () async -> String?, root: String = ""
    ) {
        self.prerequisites = prerequisites
        self.executor = executor
        self.tunnelAddress = tunnelAddress
        self.root = root
    }

    public func missingPrerequisites() async -> [String] { await prerequisites.problems() }

    public func hostname() async -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return ProcessInfo.processInfo.hostName }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    public func address() async -> CephHostAddress? {
        var address = await tunnelAddress()
        if address == nil, let route = try? await run(Self.ip, ["-j", "route", "get", "1.1.1.1"]) {
            address = OVNChassisBootstrap.parseRouteSourceIP(String(decoding: route.standardOutput, as: UTF8.self))
        }
        guard let address, let links = try? await run(Self.ip, ["-j", "addr", "show"]) else { return nil }
        return Self.address(address, inLinks: links.standardOutput)
    }

    /// Finds the network of `ip` in what `ip -j addr show` prints.
    static func address(_ ip: String, inLinks json: Data) -> CephHostAddress? {
        struct Link: Decodable {
            struct Address: Decodable {
                let local: String?
                let prefixlen: Int?
            }
            let addr_info: [Address]?
        }
        let addresses = ((try? JSONDecoder().decode([Link].self, from: json)) ?? []).flatMap { $0.addr_info ?? [] }
        guard let prefix = addresses.first(where: { $0.local == ip })?.prefixlen else { return nil }
        if let cidr = IPv4CIDR("\(ip)/\(prefix)") {
            return CephHostAddress(ip: ip, network: "\(cidr.networkAddress)/\(prefix)")
        }
        return IPv6CIDR("\(ip)/\(prefix)").map { CephHostAddress(ip: ip, network: "\($0.networkAddress)/\(prefix)") }
    }

    // MARK: SSH

    public func authorizedOrchestratorKey() async throws -> String? {
        try contents(of: Self.authorizedKeysPath).flatMap(OrchestratorKeyFile.key(in:))
    }

    public func authorizeOrchestrator(key: String) async throws {
        let path = root + Self.authorizedKeysPath
        let directory = (path as NSString).deletingLastPathComponent
        // sshd ignores the file when others can write to it or its directory.
        if !FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // A link would be replaced by a file, away from where it is managed.
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let text = try contents(of: Self.authorizedKeysPath) ?? ""
        try DurableFileWriter().write(
            Data(OrchestratorKeyFile.setting(key, in: text).utf8), to: target, permissions: 0o600)
    }

    public func revokeOrchestrator() async throws {
        guard let text = try contents(of: Self.authorizedKeysPath) else { return }
        let target = URL(fileURLWithPath: root + Self.authorizedKeysPath).resolvingSymlinksInPath().path
        try DurableFileWriter().write(
            Data(OrchestratorKeyFile.removingKey(from: text).utf8), to: target, permissions: 0o600)
    }

    // MARK: Bootstrap

    private var recordPath: String { root + Self.stateDirectory + "/bootstrap.json" }

    public func bootstrapRecord() async throws -> CephBootstrapRecord? {
        guard FileManager.default.fileExists(atPath: recordPath) else { return nil }
        return try JSONDecoder().decode(
            CephBootstrapRecord.self, from: Data(contentsOf: URL(fileURLWithPath: recordPath)))
    }

    public func save(_ record: CephBootstrapRecord?) async throws {
        guard let record else {
            guard FileManager.default.fileExists(atPath: recordPath) else { return }
            return try FileManager.default.removeItem(atPath: recordPath)
        }
        try DurableFileWriter().write(JSONEncoder().encode(record), to: recordPath)
    }

    public func localClusters() async throws -> Set<String> {
        let path = root + Self.dataDirectory
        // The Ceph packages create it, with directories that aren't clusters.
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return Set(
            try FileManager.default.contentsOfDirectory(atPath: path)
                .filter { UUID(uuidString: $0) != nil }.map { $0.lowercased() })
    }

    public func isBootstrapRunning(fsid: String) async throws -> Bool {
        let result = try await run(Self.pgrep, ["--full", "cephadm.* bootstrap .*\(fsid)"], accepting: [0, 1])
        return result.terminationStatus == 0
    }

    public func pullImage(_ image: String) async throws {
        try await run(CephHostPrerequisites.cephadm, ["--image", image, "pull"], timeout: .seconds(1800))
    }

    public func bootstrap(_ plan: CephBootstrapPlan) async throws {
        let config = root + Self.stateDirectory + "/initial.conf"
        try DurableFileWriter().write(Data(plan.initialConfig.utf8), to: config)
        var arguments = [
            "--image", plan.image, "bootstrap", "--fsid", plan.fsid, "--mon-addrv", plan.monAddress,
            // Not --skip-prepare-host: only that step looks up Podman's version, and
            // cephadm fails without it. It installs nothing on a host that has it all.
            "--config", config, "--skip-pull", "--skip-dashboard", "--skip-monitoring-stack",
            // The name is the operator's choice, and Ceph works with a full one.
            "--allow-fqdn-hostname",
        ]
        if let network = plan.clusterNetwork { arguments += ["--cluster-network", network] }
        try await run(CephHostPrerequisites.cephadm, arguments, timeout: .seconds(1200))
    }

    public func removeCluster(fsid: String) async throws {
        try await run(
            CephHostPrerequisites.cephadm, ["rm-cluster", "--fsid", fsid, "--force"], timeout: .seconds(300))
    }

    // Both run in a container of the cluster's own version: the host's tools may
    // be too old to read the admin key, as Ubuntu 26.04's are.

    public func read(_ commands: [[String]], fsid: String) async throws -> [Data] {
        // One container for all of them, which takes longer to start than they
        // take to run.
        let separator = "--- strato \(UUID().uuidString) ---\n"
        let script = commands.map { Self.withTimeout($0).map(Self.quoted).joined(separator: " ") }
            .joined(separator: " && printf %s \(Self.quoted(separator)) && ")
        let output = try await run(
            CephHostPrerequisites.cephadm, ["shell", "--fsid", fsid, "--", "sh", "-c", script], timeout: .seconds(120),
            name: commands.map { Self.name(of: $0) }.joined(separator: ", ")
        ).standardOutput
        let parts = output.split(separator: Data(separator.utf8), omittingEmptySubsequences: false).map { Data($0) }
        guard parts.count == commands.count else {
            throw CephClusterError.unexpectedOutput("Ceph's tools printed less than they were asked for")
        }
        return parts
    }

    public func problem(serving gateway: DesiredCephObjectGateway) async -> String? {
        await CephObjectGatewayProbe(wanted: gateway).problem()
    }

    public func change(_ command: [String], input: String?, fsid: String) async throws {
        var mount: [String] = []
        let file = root + Self.stateDirectory + "/input"
        if let input {
            // Not an argument, which every process on the host could read.
            try DurableFileWriter().write(Data(input.utf8), to: file, permissions: 0o600)
            mount = ["--mount", "\(file):\(Self.inputPath)"]
        }
        defer { if input != nil { try? FileManager.default.removeItem(atPath: file) } }
        try await run(
            CephHostPrerequisites.cephadm, ["shell", "--fsid", fsid] + mount + ["--"] + Self.withTimeout(command),
            timeout: .seconds(120), name: Self.name(of: command))
    }

    /// `ceph` would wait for monitors that don't answer for five minutes.
    private static func withTimeout(_ command: [String]) -> [String] {
        command.first == "ceph" ? ["ceph", "--connect-timeout", "20"] + command.dropFirst() : command
    }

    /// The command without its options.
    private static func name(of command: [String]) -> String {
        guard command != CephClusterSettings.identitiesCommand else { return "ceph auth ls" }
        guard command != CephObjectGatewayPlan.administratorCommand else { return "radosgw-admin user create" }
        guard !command.contains(where: { $0.contains(" config assimilate-conf ") }) else {
            return "ceph config assimilate-conf"
        }
        return command.prefix { !$0.hasPrefix("-") }.prefix(5).joined(separator: " ")
    }

    private static func quoted(_ argument: String) -> String {
        "'" + argument.replacing("'", with: "'\\''") + "'"
    }

    // MARK: Tools

    private func contents(of path: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: root + path) else { return nil }
        return try String(contentsOfFile: root + path, encoding: .utf8)
    }

    /// Keeps what cephadm's containers print out of the journal, where Podman writes
    /// it by default. Ceph's keys can be in it, and the agent's journal may be sent
    /// to the control plane. The daemons, which systemd starts, still log there.
    private func quietContainers() throws -> [String: String] {
        let path = root + Self.stateDirectory + "/containers.conf"
        let text = "[containers]\nlog_driver = \"none\"\n"
        if (try? String(contentsOfFile: path, encoding: .utf8)) != text {
            try DurableFileWriter().write(Data(text.utf8), to: path)
        }
        return ["CONTAINERS_CONF_OVERRIDE": path]
    }

    @discardableResult
    private func run(
        _ executable: String, _ arguments: [String], timeout: Duration = .seconds(15), accepting: Set<Int32> = [0],
        name: String? = nil
    ) async throws -> ProcessResult {
        let name = name ?? Self.name(executable, arguments)
        let result: ProcessResult
        do {
            result = try await executor.execute(
                BoundedHostCommand(
                    executable: executable, arguments: arguments, timeout: timeout, outputLimitBytes: 4 << 20,
                    environment: executable == CephHostPrerequisites.cephadm ? quietContainers() : [:]))
        } catch {
            throw CephClusterError.commandFailed("\(name) failed: \(error)")
        }
        guard accepting.contains(result.terminationStatus) else {
            throw CephClusterError.commandFailed("\(name) failed: \(Self.summary(result))")
        }
        return result
    }

    /// A command without its arguments, which nobody reading an error needs.
    private static func name(_ executable: String, _ arguments: [String]) -> String {
        let name = (executable as NSString).lastPathComponent
        let verb = arguments.first { ["pull", "bootstrap", "rm-cluster"].contains($0) }
        return [name, verb].compactMap(\.self).joined(separator: " ")
    }

    /// The lines that say what went wrong. cephadm logs its progress to the same
    /// place, and can end with a Python stack trace. Keys in it are left out: the
    /// text goes to logs and to the control plane.
    static func summary(_ result: ProcessResult) -> String {
        let lines = result.combinedOutput.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let errors = lines.filter { $0.hasPrefix("ERROR:") || $0.hasPrefix("Error ") || $0.contains("Error: ") }
        let text = (errors.isEmpty ? lines.suffix(5) : errors.suffix(3)).joined(separator: "; ")
            .replacing(/[A-Za-z0-9+\/]{38,}={0,2}/, with: "***")
        return text.isEmpty ? "exit status \(result.terminationStatus)" : String(text.prefix(1000))
    }
}
