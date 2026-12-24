import Foundation
import Logging

/// The host's FRR, as `FRRConfigurator` uses it.
public protocol FRRHosting: Sendable {
    /// Why FRR can't be configured on this host at all, or nil when it can.
    func missingTool() async -> String?
    func runningDaemons() async throws -> Set<String>
    func runningConfig() async throws -> String
    /// FRR's own config file, which it reads when it starts. Nil without one.
    func savedConfig() async throws -> String?
    func saveConfig(_ config: String) async throws
    /// Changes the running config to `config`, without touching the saved one.
    /// Throws `FRRError.refused` when FRR can't parse it, before any change.
    func load(_ config: String) async throws
    /// Stops the host's network service from deleting the routes FRR makes.
    func protectRoutes() async throws
}

public enum FRRError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unavailable(String)
    case daemonsNotRunning([String])
    case unsupportedVersion(String)
    case operatorConfig
    case refused(String)
    case loadFailed(String)

    public var description: String {
        switch self {
        case .unavailable(let reason): reason
        case .daemonsNotRunning(let names):
            "FRR isn't running \(names.joined(separator: ", ")). Turn on bgpd, bfdd and, at a peered site, "
                + "vrrpd in /etc/frr/daemons and start FRR"
        case .unsupportedVersion(let version):
            "This host has FRR \(version), and Strato needs \(FRRVersion.minimum) or later"
        case .operatorConfig:
            "FRR already has a config that Strato didn't write, so Strato leaves it alone. Remove "
                + "/etc/frr/frr.conf to let Strato manage FRR, or set manage = false under [frr]"
        case .refused(let output): "FRR can't read the new config: \(output)"
        case .loadFailed(let output): "FRR didn't accept the new config: \(output)"
        }
    }
    public var errorDescription: String? { description }
}

/// Keeps FRR's config in line with the site's settings (STR-435).
///
/// The saved file always holds the last config that loaded. A new one is loaded
/// first and saved after, so a restart of FRR or the host never picks up one
/// that failed. At a routed site that file may be all that connects the host to
/// the control plane.
public actor FRRConfigurator {
    public enum Status: Sendable, Equatable {
        /// The site gives FRR nothing to do, or nothing has been tried yet.
        case idle
        case configured
        case failed(String)
    }

    /// How long to leave a config alone after FRR refused it. Each try can reset
    /// sessions that the previous config still holds up.
    static let retryDelay: Duration = .seconds(600)
    static let requiredDaemons: Set<String> = ["bgpd", "bfdd", "zebra"]

    private let host: any FRRHosting
    private let logger: Logger
    private let now: @Sendable () -> ContinuousClock.Instant
    private var applied: (config: FRRConfig, text: String)?
    private var refused: (config: FRRConfig, at: ContinuousClock.Instant)?
    private var pending: FRRConfig?
    private var isApplying = false
    public private(set) var status: Status = .idle

    public init(
        host: any FRRHosting, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        logger: Logger
    ) {
        self.host = host
        self.now = now
        self.logger = logger
    }

    /// Called on every sync. Without a config FRR keeps what it has: this host
    /// may reach the control plane only through it, and a site that is no longer
    /// a routed site stops filling the table FRR announces.
    public func reconcile(_ config: FRRConfig?) async {
        guard let config else { return }
        pending = config
        // A sync that arrives meanwhile leaves its config for this one to apply.
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        while let next = pending {
            pending = nil
            await apply(next)
        }
    }

    /// Records settings that don't add up to a config. FRR keeps the last one.
    public func reject(_ error: FRRConfigError) {
        report(.failed(error.description))
    }

    private func apply(_ config: FRRConfig) async {
        if let refused, refused.config == config, now() < refused.at + Self.retryDelay { return }
        do {
            let saved = try await host.savedConfig()
            if let applied, applied.config == config, applied.text == saved { return report(.configured) }
            try await replace(saved, with: config)
            report(.configured)
        } catch {
            report(.failed(String(describing: error)))
        }
    }

    private func replace(_ saved: String?, with config: FRRConfig) async throws {
        if let saved, !FRRConfigFile.isManaged(saved), !FRRConfigFile.isUntouched(saved) {
            throw FRRError.operatorConfig
        }
        if let reason = await host.missingTool() { throw FRRError.unavailable(reason) }
        let required = Self.requiredDaemons.union(config.peering == nil ? [] : ["vrrpd"])
        let missing = required.subtracting(try await host.runningDaemons())
        guard missing.isEmpty else { throw FRRError.daemonsNotRunning(missing.sorted()) }

        let running = try await host.runningConfig()
        guard let version = FRRVersion(runningConfig: running) else {
            throw FRRError.unavailable("FRR didn't print its version")
        }
        guard version >= .minimum else { throw FRRError.unsupportedVersion(version.description) }

        try await host.protectRoutes()
        let text = FRRConfigRenderer.render(config, version: version)
        do {
            try await host.load(FRRConfigFile.reloadable(text, running: running))
        } catch {
            applied = nil
            refused = (config, now())
            if case FRRError.refused = error { throw error }
            await restore(saved, after: config)
            throw error
        }
        refused = nil
        // A failed save leaves `applied` unset, so the next sync tries again.
        applied = nil
        if text != saved { try await host.saveConfig(text) }
        applied = (config, text)
        logger.info(
            "Loaded FRR's config",
            metadata: [
                "links": .string(config.links.map(\.interface).joined(separator: ",")),
                "peers": .string(config.peering?.neighbors.map(\.address.description).joined(separator: ",") ?? ""),
                "asNumber": .stringConvertible(config.asNumber),
            ])
        if config.hasUnannouncedIPv6 {
            logger.warning(
                "No link in [host_uplink] links can announce this host's IPv6 addresses: each one names an IPv4 neighbor"
            )
        }
    }

    /// A load that failed may have changed some lines, so put the last working
    /// config back.
    private func restore(_ saved: String?, after config: FRRConfig) async {
        do {
            // The failed load may have added interfaces, so look again.
            let running = try await host.runningConfig()
            var previous = saved ?? FRRConfigRenderer.header + "\n"
            if !FRRConfigFile.isManaged(previous) || saved == nil {
                // Taking the loopback out of FRR would take it off the host, even
                // when the host had it before and sends tunnel traffic from it.
                previous += "\n" + FRRConfigRenderer.loopback(config).joined(separator: "\n") + "\n"
            }
            try await host.load(FRRConfigFile.reloadable(previous, running: running))
            logger.warning("Put FRR's last working config back")
        } catch {
            logger.error("Could not put FRR's last working config back: \(error)")
        }
    }

    private func report(_ new: Status) {
        guard new != status else { return }
        status = new
        if case .failed(let reason) = new { logger.error("FRR is not configured: \(reason)") }
    }
}

/// Runs FRR's own tools on this host.
public struct FRRHost: FRRInstallation {
    static let vtysh = "/usr/bin/vtysh"
    static let reloadScripts = ["/usr/lib/frr/frr-reload.py", "/usr/libexec/frr/frr-reload.py"]
    static let configPath = "/etc/frr/frr.conf"
    static let daemonsPath = "/etc/frr/daemons"
    public static let service = "frr.service"
    /// Where a new config waits until FRR has loaded it.
    static let stagingDirectory = "/var/lib/strato/frr"
    static let networkdPath = "/etc/systemd/networkd.conf.d/50-strato-frr.conf"
    /// When systemd-networkd starts, it deletes routes, next hops and rules that
    /// it didn't make. FRR doesn't notice, so a restart of networkd, such as for
    /// a package update, would cut off a host whose only routes come from FRR.
    /// The agent's own rules would be missing until its next sync.
    static let networkdConfig = """
        # Written by strato-agent, so that systemd-networkd keeps the routes and
        # rules that FRR and the agent make.
        # It counts from networkd's next start. Strato won't change this file again.
        [Network]
        ManageForeignRoutes=no
        ManageForeignNextHops=no
        ManageForeignRoutingPolicyRules=no

        """

    private let executor: any NodeDependencyCommandExecuting

    public init(executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor()) {
        self.executor = executor
    }

    public func missingTool() -> String? {
        if !FileManager.default.isExecutableFile(atPath: Self.vtysh) { return "FRR isn't installed on this host" }
        return reloadScript == nil
            ? "FRR's reload script is missing. It is usually in the frr-pythontools package" : nil
    }

    private var reloadScript: String? {
        Self.reloadScripts.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    public func runningDaemons() async throws -> Set<String> {
        let result = try await run(Self.vtysh, ["-c", "show daemons"])
        // vtysh fails when it can't reach any daemon, which means none runs.
        guard result.terminationStatus == 0 else { return [] }
        return Set(result.combinedOutput.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    public func runningConfig() async throws -> String {
        let result = try await run(Self.vtysh, ["-c", "show running-config"])
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("FRR didn't print its running config: \(Self.summary(result))")
        }
        return String(decoding: result.standardOutput, as: UTF8.self)
    }

    public func savedConfig() throws -> String? {
        guard FileManager.default.fileExists(atPath: Self.configPath) else { return nil }
        return try String(contentsOfFile: Self.configPath, encoding: .utf8)
    }

    public func saveConfig(_ config: String) throws {
        // FRR's packages give this directory and what is in it to the frr user.
        let directory = (Self.configPath as NSString).deletingLastPathComponent
        try save(config, to: Self.configPath, permissions: 0o640, ownerOf: directory)
    }

    private func save(_ text: String, to path: String, permissions: CInt, ownerOf model: String) throws {
        let owner = try FileManager.default.attributesOfItem(atPath: model)
        try DurableFileWriter().write(Data(text.utf8), to: path, permissions: permissions)
        try FileManager.default.setAttributes(
            owner.filter { [.ownerAccountID, .groupOwnerAccountID].contains($0.key) }, ofItemAtPath: path)
    }

    public func load(_ config: String) async throws {
        // The script saves the running config over frr.conf, even after a
        // failure, unless the file it reads is `frr.conf` in its config
        // directory. A directory of its own keeps the last working file safe.
        guard let reloadScript else { throw FRRError.unavailable("FRR's reload script is missing") }
        let staged = Self.stagingDirectory + "/frr.conf"
        let writer = DurableFileWriter()
        try writer.write(Data(), to: Self.stagingDirectory + "/vtysh.conf")
        try writer.write(Data(config.utf8), to: staged)

        let check = try await run(Self.vtysh, ["-C", "-f", staged])
        guard check.terminationStatus == 0 else { throw FRRError.refused(Self.summary(check)) }

        let reload = try await run(
            reloadScript, ["--reload", "--confdir", Self.stagingDirectory, staged], timeout: .seconds(60))
        guard reload.terminationStatus == 0 else { throw FRRError.loadFailed(Self.summary(reload)) }
    }

    public func protectRoutes() throws {
        guard !FileManager.default.fileExists(atPath: Self.networkdPath) else { return }
        // networkd reads this as its own user.
        let directory = (Self.networkdPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try DurableFileWriter().write(Data(Self.networkdConfig.utf8), to: Self.networkdPath, permissions: 0o644)
    }

    public func sessions() async throws -> [FRRSession] {
        let result = try await run(Self.vtysh, ["-c", "show bgp vrf all summary json"], timeout: .seconds(5))
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("FRR didn't list its BGP sessions: \(Self.summary(result))")
        }
        return try FRRSession.parse(result.standardOutput)
    }

    public func enabledDaemons() throws -> String {
        try String(contentsOfFile: Self.daemonsPath, encoding: .utf8)
    }

    public func saveEnabledDaemons(_ text: String) throws {
        try save(text, to: Self.daemonsPath, permissions: 0o644, ownerOf: Self.daemonsPath)
    }

    public func startService(restart: Bool) async throws {
        for arguments in [["enable", Self.service], [restart ? "restart" : "start", Self.service]] {
            let result = try await run(SystemdHostAdapter.defaultExecutable, arguments, timeout: .seconds(120))
            guard result.terminationStatus == 0 else {
                throw FRRError.unavailable("systemd could not start FRR: \(Self.summary(result))")
            }
        }
    }

    private func run(
        _ executable: String, _ arguments: [String], timeout: Duration = .seconds(15)
    ) async throws -> ProcessResult {
        try await executor.execute(
            BoundedHostCommand(
                executable: executable, arguments: arguments, timeout: timeout, outputLimitBytes: 1 << 20))
    }

    /// The lines that say what went wrong, without the daemons' progress.
    ///
    /// They can quote the config, so a password in it is left out: the reason
    /// goes to logs and to the control plane.
    static func summary(_ result: ProcessResult) -> String {
        var seen: Set<Substring> = []
        let lines = result.combinedOutput.split(whereSeparator: \.isNewline).filter { line in
            !["sending configuration", "] done", "Waiting for children"].contains(where: line.contains)
                && seen.insert(line).inserted
        }
        let text = lines.prefix(10).joined(separator: "; ")
            .replacing(/password \S+/, with: "password ***")
        return text.isEmpty ? "exit status \(result.terminationStatus)" : String(text.prefix(1000))
    }
}
