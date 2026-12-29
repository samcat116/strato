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
    /// Lets FRR's VRRP daemon open its sockets where AppArmor forbids it.
    /// `reloading` loads the profile even when its files already allow that.
    /// Returns whether it loaded the profile.
    func allowVRRP(reloading: Bool) async throws -> Bool
    /// Starts a VRRP group that isn't running. FRR tries only once by itself.
    func startVRRP(group: Int, on interface: String) async throws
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
        case .unsupportedVersion(let message):
            message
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
    /// The profile that is loaded may be older than its files, because an agent
    /// can stop in between. So each run of the agent loads it once.
    private var hasLoadedVRRPProfile = false
    /// VRRP may have failed to start before `allowVRRP`, also under the agent's
    /// last run. `startVRRP` leaves a group alone that runs.
    private var needsVRRPStart = true
    /// Why the last `allowVRRP` failed.
    private var vrrpFailure: String?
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
            if let applied, applied.config == config, applied.text == saved {
                // Its failure doesn't stop a config from being applied, so it
                // needs its own retry.
                if config.peering != nil {
                    await allowVRRP()
                    try await startVRRP(config)
                }
                return report(.configured)
            }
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
        guard let version = SoftwareVersion(runningConfig: running) else {
            throw FRRError.unavailable("FRR didn't print its version")
        }
        if let failure = DependencyVersionPolicy.frr.incompatibility(of: version) {
            throw FRRError.unsupportedVersion(failure.message)
        }

        try await host.protectRoutes()
        if config.peering != nil { await allowVRRP() }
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
        // FRR has another config now. If the rest fails, `applied` stays unset, so
        // the next sync tries again.
        applied = nil
        try await startVRRP(config)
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

    /// Without VRRP the host still exchanges routes, so a failure doesn't stop the
    /// rest. `FRRDependencyModule` reports a host that can't take the address.
    private func allowVRRP() async {
        do {
            let hasChanged = try await host.allowVRRP(reloading: !hasLoadedVRRPProfile)
            hasLoadedVRRPProfile = true
            vrrpFailure = nil
            guard hasChanged else { return }
            needsVRRPStart = true
            logger.info("Loaded the AppArmor profile that lets FRR's vrrpd open raw sockets")
        } catch {
            hasLoadedVRRPProfile = false
            let failure = String(describing: error)
            guard failure != vrrpFailure else { return }
            vrrpFailure = failure
            logger.warning("Could not change the AppArmor profile of FRR's vrrpd: \(failure)")
        }
    }

    private func startVRRP(_ config: FRRConfig) async throws {
        guard let peering = config.peering, needsVRRPStart, hasLoadedVRRPProfile else { return }
        try await host.startVRRP(group: peering.shared.routerID, on: peering.interface)
        needsVRRPStart = false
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

    static let apparmorDirectory = "/etc/apparmor.d"
    static let apparmorProfiles = "/sys/kernel/security/apparmor/profiles"
    static let apparmorParser = "/usr/sbin/apparmor_parser"
    /// Ubuntu 26.04's profile for vrrpd leaves this out, unlike the ones for bgpd
    /// and bfdd, and without it vrrpd can't send or receive anything (STR-449).
    static let vrrpRule = "capability net_raw,"

    private let executor: any NodeDependencyCommandExecuting
    /// Where the host's files are. Only tests have them somewhere else.
    private let root: String

    public init(executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor()) {
        self.init(executor: executor, root: "")
    }

    init(executor: any NodeDependencyCommandExecuting, root: String) {
        self.executor = executor
        self.root = root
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

    /// Query the running zebra daemon, not the vtysh or zebra executable on
    /// disk. This is the same FRR component whose installed version we read.
    /// The text form works on older daemons too (including versions below
    /// Strato's compatibility floor, which did not implement the JSON form).
    public func runningVersion() async -> String? {
        guard let result = try? await run(Self.vtysh, ["-d", "zebra", "-c", "show version"], timeout: .seconds(3)),
            result.terminationStatus == 0,
            let line = String(decoding: result.standardOutput, as: UTF8.self).split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("FRRouting ") }),
            let version = line.split(whereSeparator: \.isWhitespace).dropFirst().first
        else { return nil }
        return SoftwareVersion(parsing: String(version))?.description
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

    public func allowVRRP(reloading: Bool) async throws -> Bool {
        let profile = root + Self.apparmorDirectory + "/vrrpd"
        guard FileManager.default.fileExists(atPath: profile) else { return false }
        // The profile includes this file, which is there for a host's own rules.
        let directory = root + Self.apparmorDirectory + "/local"
        let path = directory + "/vrrpd"
        var rules = ""
        if FileManager.default.fileExists(atPath: path) { rules = try String(contentsOfFile: path, encoding: .utf8) }
        let isAllowed = rules.split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == Self.vrrpRule }
        guard !isAllowed || reloading else { return false }
        if !isAllowed {
            if !rules.isEmpty, !rules.hasSuffix("\n") { rules += "\n" }
            rules += "# Added by strato-agent: VRRP needs raw sockets.\n\(Self.vrrpRule)\n"
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try DurableFileWriter().write(Data(rules.utf8), to: path, permissions: 0o644)
        }
        // Without a loaded profile, AppArmor is off or doesn't confine vrrpd.
        let loaded = (try? String(contentsOfFile: root + Self.apparmorProfiles, encoding: .utf8)) ?? ""
        guard loaded.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("vrrpd ") }) else {
            return false
        }
        // It also applies to the vrrpd that is running.
        let result = try await run(Self.apparmorParser, ["--replace", profile])
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("apparmor_parser failed: \(Self.summary(result))")
        }
        return true
    }

    public func startVRRP(group: Int, on interface: String) async throws {
        guard try await vrrpGroups().contains(where: { !$0.isRunning }) else { return }
        let commands = [
            "configure terminal", "interface \(interface)", "vrrp \(group) shutdown", "no vrrp \(group) shutdown",
        ]
        let result = try await run(Self.vtysh, commands.flatMap { ["-c", $0] })
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("FRR didn't start VRRP: \(Self.summary(result))")
        }
    }

    public func vrrpGroups() async throws -> [VRRPGroup] {
        let result = try await run(Self.vtysh, ["-c", "show vrrp json"], timeout: .seconds(5))
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("FRR didn't list its VRRP groups: \(Self.summary(result))")
        }
        return try VRRPGroup.parse(result.standardOutput)
    }

    public func sessions() async throws -> [FRRSession] {
        let result = try await run(Self.vtysh, ["-c", "show bgp vrf all summary json"], timeout: .seconds(5))
        guard result.terminationStatus == 0 else {
            throw FRRError.unavailable("FRR didn't list its BGP sessions: \(Self.summary(result))")
        }
        return try FRRSession.parse(result.standardOutput)
    }

    /// Whether any BGP session is up. Nil when FRR doesn't say, which is no
    /// reason to believe that they are all down.
    public func hasSession() async -> Bool? {
        do {
            return try await sessions().contains(where: \.isEstablished)
        } catch {
            guard let daemons = try? await runningDaemons() else { return nil }
            return daemons.contains("bgpd") ? nil : false
        }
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
