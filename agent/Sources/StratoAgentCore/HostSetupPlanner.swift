import Foundation
import Logging
import StratoShared

/// Compares a host with what this release's installer would make of it, and
/// lists the differences. Reads only.
///
/// It looks at the host itself and not at the release that last set it up: a
/// host can be ahead of that where someone updated it by hand, and behind where
/// someone removed something.
///
/// What the list leaves out: the SPIRE agent's own config, because it has the
/// host's join token and server, and the sandbox guest image, which doesn't say
/// which release it is from.
public struct HostSetupPlanner {
    let host: HostSetupHost
    let options: HostSetupOptions
    let architecture: HostSoftwareCatalog.Architecture
    /// Nil when the agent's config can't be read.
    let config: AgentConfig?

    /// - Returns: nil on a host that the installer didn't set up.
    public static func report() async -> HostSetupReport? { await report(on: .current, architecture: .current) }

    static func report(
        on host: HostSetupHost, architecture: HostSoftwareCatalog.Architecture
    ) async -> HostSetupReport? {
        let options: HostSetupOptions
        do {
            guard let known = try await HostSetupOptions.read(from: host) else { return nil }
            options = known
        } catch {
            return HostSetupReport(mode: HostSetupOptions.Mode.managed.rawValue, problem: "\(error)")
        }
        guard options.mode == .managed else {
            return HostSetupReport(mode: options.mode.rawValue, appliedVersion: options.appliedVersion)
        }
        let quiet = Logger(label: "strato-agent.host-setup") { _ in SwiftLogNoOpLogHandler() }
        let planner = HostSetupPlanner(
            host: host, options: options, architecture: architecture,
            config: try? await AgentConfig.load(from: host.root + HostSetupPaths.agentConfig, logger: quiet))
        return HostSetupReport(
            mode: options.mode.rawValue, appliedVersion: options.appliedVersion, changes: await planner.changes())
    }

    /// What the agent runs with. The installer never changes it in a config that
    /// exists, so the config wins over what is written down.
    private var usesOVN: Bool { (config?.networkMode ?? options.networkMode) == .ovn }

    /// In the order in which the installer does them.
    func changes() async -> [HostSetupChange] {
        var changes = protectionChanges()
        changes += await packageChanges()
        changes += await libvirtChanges()
        changes += frrChanges()
        changes += await programChanges()
        changes += agentUnitChanges(libvirtSocket: await libvirtSockets()?.first { $0.enabled }?.name)
        if options.usesSystemd { changes += unitChange(.spireAgent) }
        if options.hasTelemetry { changes += telemetryChanges() }
        return changes
    }

    // MARK: - Packages and updates

    /// Keeps Ubuntu from restarting the agent and the VMs' network by itself.
    private func protectionChanges() -> [HostSetupChange] {
        guard host.exists("/usr/bin/apt-get") else { return [] }
        var behind = !Self.sameLines(host.text(HostSetupPaths.needrestart), HostSetupFiles.needrestart)
        if options.installsPackages, usesOVN {
            behind =
                behind
                || !Self.sameLines(host.text(HostSetupPaths.unattendedUpgrades), HostSetupFiles.unattendedUpgrades)
        }
        guard behind else { return [] }
        return [
            HostSetupChange(
                id: "service-protection",
                summary: "Keep automatic Ubuntu updates from restarting the agent and the VMs' network.")
        ]
    }

    /// Whether both say the same, apart from comments.
    private static func sameLines(_ text: String?, _ wanted: String) -> Bool {
        func lines(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("//") }
        }
        return text.map(lines) == lines(wanted)
    }

    private func packageChanges() async -> [HostSetupChange] {
        guard options.installsPackages, let installed = await host.installedPackages() else { return [] }
        var enabled: Set<HostSoftwareCatalog.InstallWhen> = [.base]
        if usesOVN { enabled.insert(.ovn) }
        if options.isCephClusterHost { enabled.insert(.cephCluster) }
        if options.hasTelemetry { enabled.insert(.telemetry) }
        let missing = HostSoftwareCatalog.packages(when: enabled, on: architecture).map(\.name)
            .filter { !installed.contains($0) }
        guard !missing.isEmpty else { return [] }
        return [
            HostSetupChange(
                id: "packages",
                summary: "Install \(missing.count == 1 ? "the package" : "\(missing.count) packages"): "
                    + "\(missing.joined(separator: ", ")).",
                interrupts: "Installing packages can also update ones they depend on, which can restart services.",
                needsOperator: true)
        ]
    }

    // MARK: - Shared services

    private struct Socket { let name: String, enabled: Bool }

    /// libvirt's sockets that this host has. The first enabled one is the one
    /// that qemu:///system answers on. Nil when systemd can't be asked.
    private func libvirtSockets() async -> [Socket]? {
        var sockets: [Socket] = []
        for name in ["virtqemud.socket", "libvirtd.socket"] {
            guard
                let state = await host.output(
                    "/usr/bin/systemctl", ["show", name, "--property=LoadState,UnitFileState"])
            else { return nil }
            let settings = HostSettingsText(state)
            guard settings.value(of: "LoadState") == "loaded" else { continue }
            sockets.append(
                Socket(name: name, enabled: settings.value(of: "UnitFileState")?.hasPrefix("enabled") == true))
        }
        return sockets
    }

    private func libvirtChanges() async -> [HostSetupChange] {
        var changes: [HostSetupChange] = []
        if options.configuresLibvirt, let text = host.text(HostSetupPaths.qemuConfig) {
            let current = HostSettingsText(text)
            let wrong = HostSoftwareCatalog.libvirt.settings.filter { current.value(of: $0.key) != $0.value }
            if !wrong.isEmpty {
                changes.append(
                    HostSetupChange(
                        id: "libvirt-config",
                        summary: "Set \(wrong.map { "\($0.key) = \($0.value)" }.joined(separator: ", ")) in "
                            + "\(HostSetupPaths.qemuConfig) and restart libvirt.",
                        interrupts: "VMs keep running. A migration, snapshot or backup that is under way fails.",
                        needsOperator: true))
            }
        }
        if options.configuresLibvirt, host.exists(HostSetupPaths.appArmorAbstraction),
            !(host.text(HostSetupPaths.localAppArmorAbstraction) ?? "")
                .split(whereSeparator: \.isNewline).contains(where: { $0 == HostSetupFiles.appArmorRule })
        {
            changes.append(
                HostSetupChange(
                    id: "apparmor", summary: "Allow QEMU to read the config of Ceph volumes, in AppArmor's rules."))
        }
        guard options.usesSystemd else { return changes }
        if let sockets = await libvirtSockets(), let first = sockets.first, !sockets.contains(where: \.enabled) {
            changes.append(
                HostSetupChange(
                    id: "libvirt-socket", summary: "Start \(first.name) at every boot.", needsOperator: true))
        }
        // Strato doesn't use it, and it runs a DNS server on this host.
        if let network = await host.output("/usr/bin/virsh", ["-c", "qemu:///system", "net-info", "default"]),
            network.firstMatch(of: /(?m)^Autostart:\s+yes/) != nil
        {
            changes.append(
                HostSetupChange(
                    id: "libvirt-default-network",
                    summary: "Turn off libvirt's own network \"default\", which Strato doesn't use.",
                    interrupts: "VMs from outside Strato that use it lose their network.", needsOperator: true))
        }
        return changes
    }

    private func frrChanges() -> [HostSetupChange] {
        guard usesOVN, options.usesSystemd, config?.manageFRR != false,
            let daemons = host.text("/etc/frr/daemons"),
            host.text("/etc/frr/frr.conf").map({ FRRConfigFile.isManaged($0) || FRRConfigFile.isUntouched($0) })
                ?? true
        else { return [] }
        guard FRRDaemons.enabling(FRRSetup.enabledDaemons, in: daemons) != daemons else { return [] }
        return [
            HostSetupChange(
                id: "frr-daemons",
                summary: "Turn on FRR's \(FRRSetup.enabledDaemons.joined(separator: ", ")) and restart FRR.",
                interrupts: "At a BGP site this host drops its sessions, and VMs lose their connection for a moment.",
                needsOperator: true)
        ]
    }

    // MARK: - Strato's own programs

    private func programChanges() async -> [HostSetupChange] {
        var changes = await programChange(
            HostSoftwareCatalog.spireAgent, path: "\(options.binDirectory)/spire-agent",
            interrupts: "The SPIRE agent restarts, which takes a few seconds. VMs and the Strato agent keep running. "
                + "The SPIRE server has to be updated first.",
            needsOperator: true)
        let coredns = "\(options.binDirectory)/coredns"
        // A path in the agent's config is the operator's own CoreDNS.
        if usesOVN, config?.resolver?.corednsBinaryPath ?? coredns == coredns {
            changes += await programChange(HostSoftwareCatalog.coredns, path: coredns, arguments: ["-version"])
        }
        if options.hasTelemetry {
            let interrupts = "This host's metrics and logs arrive a few seconds late."
            changes += await programChange(
                HostSoftwareCatalog.alloy, path: HostSetupPaths.alloy, interrupts: interrupts)
            changes += await programChange(
                HostSoftwareCatalog.spiffeHelper, path: "\(options.binDirectory)/spiffe-helper",
                arguments: ["-version"], interrupts: interrupts)
        }
        return changes
    }

    /// A newer version than the list's stays: someone put it there.
    private func programChange(
        _ entry: HostSoftwareCatalog.Entry, path: String, arguments: [String] = ["--version"],
        interrupts: String? = nil, needsOperator: Bool = false
    ) async -> [HostSetupChange] {
        guard let version = options.chosenVersion(of: entry) ?? entry.release?.version,
            let wanted = SoftwareVersion(parsing: version)
        else { return [] }
        let name = entry.versionPolicy.software
        let installed = await host.version(of: path, arguments: arguments)
        if let installed, installed >= wanted { return [] }
        let summary = installed.map { "Update \(name) from \($0) to \(wanted)." } ?? "Install \(name) \(wanted)."
        return [
            HostSetupChange(
                id: entry.id, summary: summary.replacingOccurrences(of: " The ", with: " the "),
                interrupts: interrupts, needsOperator: needsOperator)
        ]
    }

    // MARK: - Services

    /// A service whose unit file the installer writes.
    private struct Unit {
        let name: String
        let template: @Sendable (HostSetupOptions) -> String

        static let spireAgent = Unit(name: "spire-agent.service") {
            HostSetupFiles.spireUnit(binDirectory: $0.binDirectory)
        }
        static let spiffeHelper = Unit(name: AlloyDependencyModule.helperService) {
            HostSetupFiles.helperUnit(binDirectory: $0.binDirectory)
        }
        static let alloy = Unit(name: AlloyDependencyModule.service) { _ in HostSetupFiles.alloyUnit }
    }

    private func agentUnitChanges(libvirtSocket: String?) -> [HostSetupChange] {
        let path = HostSetupPaths.unit(HostSetupPaths.agentUnit)
        // Without it, something else runs the agent.
        guard options.usesSystemd, host.isRegularFile(path), let text = host.text(path),
            let run = HostSettingsText(text).value(of: "ExecStart")
        else { return [] }
        return fileChange(
            id: HostSetupPaths.agentUnit, path: path,
            wanted: HostSetupFiles.agentUnit(
                run: run, repository: options[.repository] ?? HostSetupOptions.defaultRepository,
                libvirtSocket: libvirtSocket,
                usesOVN: usesOVN),
            lists: HostSetupFiles.unitLists)
    }

    private func unitChange(_ unit: Unit) -> [HostSetupChange] {
        fileChange(
            id: unit.name, path: HostSetupPaths.unit(unit.name), wanted: unit.template(options),
            lists: HostSetupFiles.unitLists)
    }

    /// What a file with settings lacks. Settings that someone changed or added
    /// stay as they are.
    private func fileChange(
        id: String, path: String, wanted: String, lists: Set<String> = [], outdated: [String: Set<String>] = [:]
    ) -> [HostSetupChange] {
        guard let text = host.text(path) else {
            return [HostSetupChange(id: id, summary: "Create \(path).")]
        }
        let missing = HostSettingsText(text).missing(
            from: HostSettingsText(wanted), lists: lists, outdated: outdated)
        guard !missing.isEmpty else { return [] }
        let settings = missing.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        return [HostSetupChange(id: id, summary: "Add \(settings) to \(path).")]
    }

    // MARK: - Telemetry

    private func telemetryChanges() -> [HostSetupChange] {
        var changes: [HostSetupChange] = []
        let usesOldAlloy =
            host.text(HostSetupPaths.unit(AlloyDependencyModule.oldService))
            .map(AlloyDependencyModule.isOurs(unitFile:)) ?? false
        changes += fileChange(
            id: "spiffe-helper-config", path: HostSetupPaths.helperConfig, wanted: HostSetupFiles.helperConfig,
            // Where older releases kept Alloy's files.
            outdated: ["cert_dir": ["\"/var/lib/alloy/certs\""]])
        changes += unitChange(.spiffeHelper)
        if usesOldAlloy {
            changes.append(
                HostSetupChange(
                    id: "alloy-service",
                    summary: "Move Strato's Alloy from \(AlloyDependencyModule.oldService) to "
                        + "\(AlloyDependencyModule.service), so that this host can run another Alloy.",
                    interrupts: "This host's metrics and logs arrive a few seconds late."))
        } else {
            changes += unitChange(.alloy)
        }

        let alloyConfig =
            host.text(HostSetupPaths.alloyConfig) ?? (usesOldAlloy ? host.text(HostSetupPaths.oldAlloyConfig) : nil)
        guard let alloyConfig else {
            return changes + [
                HostSetupChange(id: "alloy-config", summary: "Create \(HostSetupPaths.alloyConfig).")
            ]
        }
        if Self.takesAgentReceiver(alloyConfig) {
            changes.append(
                HostSetupChange(
                    id: "agent-metrics", summary: "Collect the agent's own metrics through Alloy.",
                    interrupts: "This host's metrics and logs arrive a few seconds late."))
        } else if alloyConfig.contains(#"otelcol.receiver.otlp "strato_agent""#), !saysWhereAgentMetricsGo() {
            changes.append(
                HostSetupChange(id: "agent-metrics", summary: "Have the agent send its own metrics to Alloy."))
        }
        return changes
    }

    /// Whether the agent's receiver can be added to this `config.alloy`. Only to
    /// one the installer wrote, and that nobody added OpenTelemetry to: a second
    /// component of the same name would keep Alloy from starting.
    static func takesAgentReceiver(_ config: String) -> Bool {
        let lines = config.split(whereSeparator: \.isNewline)
        return lines.contains { $0.hasPrefix("// Written by install.sh") }
            && lines.contains { $0.hasPrefix(#"prometheus.remote_write "strato""#) }
            && !config.contains("otelcol.") && !config.contains(":4318")
    }

    /// Whether something tells the agent already: a drop-in of its unit, or
    /// `[telemetry]` in its config.
    private func saysWhereAgentMetricsGo() -> Bool {
        let settings = HostSettingsText(host.text(HostSetupPaths.agentConfig) ?? "").settings
        if settings.contains(where: { $0.section == "telemetry" && ["otlp_endpoint", "metrics"].contains($0.key) }) {
            return true
        }
        let dropIns =
            (try? FileManager.default.contentsOfDirectory(atPath: host.root + HostSetupPaths.agentDropIns)) ?? []
        return dropIns.filter { $0.hasSuffix(".conf") }.contains {
            host.text("\(HostSetupPaths.agentDropIns)/\($0)")?.contains("TELEMETRY_OTLP_ENDPOINT=") == true
        }
    }
}

extension HostSoftwareCatalog {
    /// The apt packages of everything that is installed in one of `cases`.
    static func packages(when cases: Set<InstallWhen>, on architecture: Architecture) -> [Package] {
        document.software.filter { $0.provisioning == .apt && cases.contains($0.installWhen) }
            .flatMap(\.packages).filter { $0.architectures.contains(architecture) }
    }
}

extension HostSoftwareCatalog.Architecture {
    #if arch(arm64)
    static let current = Self.arm64
    #else
    static let current = Self.x86_64
    #endif
}
