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
    public static func report() async -> HostSetupReport? {
        guard var report = await report(on: .current, architecture: .current) else { return nil }
        report.makesChanges = HostSetupInstaller.canChangeThisHost
        return report
    }

    static func report(
        on host: HostSetupHost, architecture: HostSoftwareCatalog.Architecture
    ) async -> HostSetupReport? {
        do {
            guard let planner = try await planner(for: host, architecture: architecture) else { return nil }
            return await planner.report()
        } catch {
            return HostSetupReport(mode: HostSetupOptions.Mode.managed.rawValue, problem: "\(error)")
        }
    }

    func report() async -> HostSetupReport {
        HostSetupReport(
            mode: options.mode.rawValue, appliedVersion: options.appliedVersion,
            // Another tool's host is left alone.
            changes: options.mode == .managed ? await changes() : [],
            recentChanges: HostSetupRecord.read(from: host).changes.suffix(10).map(HostSetupPastChange.init),
            packagesCheckedAt: options.mode == .managed && updatesNetworkPackages
                ? host.packagesCheckedAt() : nil)
    }

    /// - Returns: nil on a host that the installer didn't set up.
    /// - Throws: when this host's choices can't be read, or the installer never
    ///   finished here.
    static func planner(
        for host: HostSetupHost, architecture: HostSoftwareCatalog.Architecture
    ) async throws -> HostSetupPlanner? {
        guard let options = try await HostSetupOptions.read(from: host) else { return nil }
        if options.mode == .managed {
            for path in [HostSetupPaths.agentConfig, HostSetupPaths.spireConfig] where !host.exists(path) {
                throw HostSetupIncomplete(missing: path)
            }
        }
        let quiet = Logger(label: "strato-agent.host-setup") { _ in SwiftLogNoOpLogHandler() }
        return HostSetupPlanner(
            host: host, options: options, architecture: architecture,
            config: try? await AgentConfig.load(from: host.root + HostSetupPaths.agentConfig, logger: quiet))
    }

    /// What the agent runs with. The installer never changes it in a config that
    /// exists, so the config wins over what is written down.
    var usesOVN: Bool { (config?.networkMode ?? options.networkMode) == .ovn }

    func changes() async -> [HostSetupChange] { await steps().map(\.change) }

    /// Everything that makes the host differ, in the order in which it is done.
    func steps() async -> [HostSetupStep] {
        var steps = protectionSteps() + ownershipSteps()
        steps += await packageSteps()
        let updates = await packageUpdateSteps()
        steps += updates
        steps += await sharedServiceSteps(updates: updates)
        steps += await libvirtSteps()
        steps += frrSteps()
        steps += await programSteps()
        steps += agentUnitSteps(libvirtSocket: await libvirtSockets()?.first { $0.enabled }?.name)
        if options.usesSystemd { steps += spireUnitSteps() }
        if options.hasTelemetry { steps += telemetrySteps() }
        steps += unfinishedRestarts(besides: Set(steps.flatMap(\.restarts)))
        // The sort is stable, so the steps of a group keep their order.
        return Self.holdingBack(
            Self.leavingUnreviewedDownloads(steps.map(refusingLinks)).sorted { $0.group < $1.group })
    }

    /// A checksum from beside a download isn't enough for Strato to run the program
    /// as root when nobody asked for it. The rest of its group may need the program.
    private static func leavingUnreviewedDownloads(_ steps: [HostSetupStep]) -> [HostSetupStep] {
        let groups = steps.filter { step in
            step.actions.contains {
                guard case .install(let download) = $0 else { return false }
                return download.asset.sha256 == nil
            }
        }.map(\.group)
        return steps.map { step in
            var step = step
            if groups.contains(step.group) { step.change.needsOperator = true }
            return step
        }
    }

    /// Steps of one group can need each other, so one that something is in the
    /// way of holds the others back. An operator's run stops at any of them.
    private static func holdingBack(_ steps: [HostSetupStep]) -> [HostSetupStep] {
        let blocked = Dictionary(
            steps.filter { !$0.change.needsOperator && $0.change.optionalConflict != nil }.map { ($0.group, $0) },
            uniquingKeysWith: { first, _ in first })
        return steps.map { step in
            guard !step.change.needsOperator, step.change.optionalConflict == nil, let blocker = blocked[step.group]
            else { return step }
            var step = step
            step.change.conflict = "It waits for another step: \(blocker.change.summary)"
            return step
        }
    }

    /// Restarts that an earlier run owed, when it was interrupted between a
    /// change and its restart. Nothing on disk shows that a service still runs
    /// with the old files.
    private func unfinishedRestarts(besides planned: Set<String>) -> [HostSetupStep] {
        HostSetupRecord.read(from: host).unfinishedRestarts.filter { !planned.contains($0) }.map { unit in
            HostSetupStep(
                change: HostSetupChange(
                    id: "restart-\(unit)", summary: "Restart \(unit), which an interrupted setup left out.",
                    interrupts: HostSetupService.interrupts(unit), needsOperator: HostSetupService.needsOperator(unit)),
                group: HostSetupService.group(of: unit), actions: [], restarts: [unit])
        }
    }

    /// Something that manages this host with links wouldn't expect a file there.
    private func refusingLinks(_ step: HostSetupStep) -> HostSetupStep {
        let paths = step.actions.compactMap { action -> String? in
            switch action {
            case .write(_, let path, _): path
            case .install(let download): download.path
            default: nil
            }
        }
        guard step.change.optionalConflict == nil, let link = paths.first(where: host.isLink) else { return step }
        var step = step
        step.change.conflict = "\(link) is a link, so something else manages it. Make this change there."
        return step
    }

    // MARK: - Packages and updates

    /// Keeps Ubuntu from restarting the agent and the VMs' network by itself.
    private func protectionSteps() -> [HostSetupStep] {
        guard host.exists("/usr/bin/apt-get") else { return [] }
        var files = [(HostSetupPaths.needrestart, HostSetupFiles.needrestart)]
        if options.installsPackages, usesOVN {
            files.append((HostSetupPaths.unattendedUpgrades, HostSetupFiles.unattendedUpgrades))
        }
        files.removeAll { Self.sameLines(host.text($0.0), $0.1) }
        guard !files.isEmpty else { return [] }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "service-protection",
                    summary: "Keep automatic Ubuntu updates from restarting the agent and the VMs' network."),
                group: .protection, actions: files.map { .write($0.1, to: $0.0) })
        ]
    }

    /// Gives programs that root runs, and the sandbox guest image, back to root.
    /// Earlier releases left them with the user ID from the archive they came in,
    /// and a user of this host with that ID could have replaced them.
    private func ownershipSteps() -> [HostSetupStep] {
        var files = ["strato-agent", "spire-agent", "spiffe-helper", "coredns", "tayga"]
            .map { "\(options.binDirectory)/\($0)" }
        files.append(HostSetupPaths.alloy)
        let firecrackers = FirecrackerInstallations.stratoDirectory
        for version in host.entries(of: firecrackers) {
            files += ["firecracker", "jailer"].map { "\(firecrackers)/\(version)/\($0)" }
        }
        // An update that goes wrong puts the earlier program back.
        files += files.map { $0 + ".prev" }
        let guest = (HostSetupPaths.sandboxGuest as NSString).deletingLastPathComponent
        files += host.entries(of: guest).map { "\(guest)/\($0)" }
        files = files.filter { host.isRegularFile($0) && host.owner(host.root + $0).map { $0 != 0 } ?? false }
        guard !files.isEmpty else { return [] }
        let names = Set(
            files.map { file in
                file.hasPrefix(guest)
                    ? "the sandbox guest image"
                    : (file as NSString).lastPathComponent.replacingOccurrences(of: ".prev", with: "")
            }
        ).sorted()
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "program-owners",
                    summary: "Give these files back to root, because another user ID owns them: "
                        + names.joined(separator: ", ") + "."),
                group: .protection, actions: [.run("/usr/bin/chown", ["root:root"] + files)])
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

    private func packageSteps() async -> [HostSetupStep] {
        guard options.installsPackages, let installed = await host.installedPackages() else { return [] }
        var enabled: Set<HostSoftwareCatalog.InstallWhen> = [.base]
        if usesOVN { enabled.insert(.ovn) }
        if options.isCephClusterHost { enabled.insert(.cephCluster) }
        if options.hasTelemetry { enabled.insert(.telemetry) }
        // cephadm runs with either engine, and it would prefer a new Podman to the
        // Docker that runs this host's part of the cluster.
        let hasDocker = host.exists("/usr/bin/docker")
        let missing = HostSoftwareCatalog.packages(when: enabled, on: architecture)
            .filter { !installed.contains($0.name) && !($0.name == "podman" && hasDocker) }
        guard !missing.isEmpty else { return [] }

        // On their own, because what they recommend must not come along.
        let batches = [false, true].map { alone in
            (names: missing.filter { $0.noInstallRecommends == alone }.map(\.name), recommended: !alone)
        }.filter { !$0.names.isEmpty }
        var updated: [String] = []
        var conflict: String?
        for batch in batches {
            let simulation = await host.simulateInstalling(batch.names, recommended: batch.recommended)
            conflict = Self.conflict(simulation, names: batch.names) ?? conflict
            if case .possible(let others, _) = simulation { updated += others }
        }
        let names = missing.map(\.name)
        let brought = HostSoftwareCatalog.document.software.filter { entry in
            entry.provisioning == .apt && enabled.contains(entry.installWhen)
                && entry.packages.contains { names.contains($0.name) }
        }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "packages",
                    summary: "Install \(names.count == 1 ? "the package" : "\(names.count) packages"): "
                        + "\(names.joined(separator: ", ")).",
                    interrupts: updated.isEmpty
                        ? "VMs keep running. Services that use a library of these packages can restart, which takes "
                            + "seconds."
                        : "This also updates \(updated.joined(separator: ", ")). Their services can restart, which "
                            + "takes seconds.",
                    needsOperator: true, conflict: conflict,
                    clears: brought.flatMap { entry in
                        entry.binaries.map { HostRequirementCheck.missingID($0, of: entry) }
                    }),
                group: .packages,
                actions: batches.map { .installPackages($0.names, recommended: $0.recommended) })
        ]
    }

    // MARK: - Shared services

    /// Services that were here before, in a version that Strato can't use. They
    /// aren't Strato's to replace with something else than the host's packages.
    ///
    /// - Parameter updates: The steps that install newer packages.
    private func sharedServiceSteps(updates: [HostSetupStep]) async -> [HostSetupStep] {
        var installed: [(HostSoftwareCatalog.Entry, HostSetupStep.Group, SoftwareVersion?)] = []
        let daemon = await host.output("/usr/bin/virsh", ["-c", "qemu:///system", "version", "--daemon"])
        let libvirt = daemon?.firstMatch(of: /Running against daemon: (\d+(?:\.\d+)+)/)
        installed.append(
            (HostSoftwareCatalog.libvirt, .libvirt, libvirt.flatMap { .init(parsing: String($0.output.1)) }))
        if usesOVN {
            installed.append(
                (HostSoftwareCatalog.ovnHost, .ovn, await host.version(of: "/usr/bin/ovn-controller")))
            // Other sites have no use for FRR.
            if host.text("/etc/frr/frr.conf").map(FRRConfigFile.isManaged) == true {
                installed.append((HostSoftwareCatalog.frr, .frr, await host.version(of: "/usr/lib/frr/zebra")))
            }
        }
        return installed.compactMap { entry, group, version in
            guard let version, let minimum = entry.versionPolicy.minimum, version < minimum,
                !updates.contains(where: { $0.change.clears.contains(HostRequirementCheck.versionID(of: entry)) })
            else { return nil }
            let name = entry.versionPolicy.software
            return HostSetupStep(
                change: HostSetupChange(
                    id: "\(entry.id)-version", summary: "Update \(name) from \(version) to \(minimum) or newer.",
                    needsOperator: true,
                    conflict: "Strato doesn't replace the \(name) that a host has. Update it with the host's packages: "
                        + "Ubuntu 26.04 and newer have a version that fits.",
                    clears: [HostRequirementCheck.versionID(of: entry)]),
                group: group, actions: [])
        }
    }

    private struct Socket {
        let name: String, enabled: Bool
        var service: String { name.replacingOccurrences(of: ".socket", with: ".service") }
    }

    /// libvirt's sockets that this host has. The first enabled one is the one
    /// that qemu:///system answers on. Nil when systemd can't be asked.
    private func libvirtSockets() async -> [Socket]? {
        var sockets: [Socket] = []
        for name in ["virtqemud.socket", "libvirtd.socket"] {
            guard
                let state = await host.output(
                    SystemdHostAdapter.defaultExecutable, ["show", name, "--property=LoadState,UnitFileState"])
            else { return nil }
            let settings = HostSettingsText(state)
            guard settings.value(of: "LoadState") == "loaded" else { continue }
            sockets.append(
                Socket(name: name, enabled: settings.value(of: "UnitFileState")?.hasPrefix("enabled") == true))
        }
        return sockets
    }

    private func libvirtSteps() async -> [HostSetupStep] {
        var steps: [HostSetupStep] = []
        let sockets = options.usesSystemd ? await libvirtSockets() ?? [] : []
        let used = sockets.first(where: \.enabled) ?? sockets.first
        if options.configuresLibvirt, let text = host.text(HostSetupPaths.qemuConfig) {
            let current = HostSettingsText(text)
            let wrong = HostSoftwareCatalog.libvirt.settings.filter { current.value(of: $0.key) != $0.value }
            if !wrong.isEmpty {
                let config = wrong.reduce(text) { text, setting in
                    // Numbers are bare in this file, and text has quotes.
                    let value = Int(setting.value) == nil ? "\"\(setting.value)\"" : setting.value
                    return HostSettingsText.setting(setting.key, to: value, in: text)
                }
                steps.append(
                    HostSetupStep(
                        change: HostSetupChange(
                            id: "libvirt-config",
                            summary: "Set \(wrong.map { "\($0.key) = \($0.value)" }.joined(separator: ", ")) in "
                                + "\(HostSetupPaths.qemuConfig) and restart libvirt.",
                            interrupts: HostSetupService.interrupts(HostSetupService.libvirt[0]), needsOperator: true),
                        group: .libvirt, actions: [.write(config, to: HostSetupPaths.qemuConfig, permissions: 0o600)],
                        restarts: used.map { [$0.service] } ?? []))
            }
        }
        let rules = host.text(HostSetupPaths.localAppArmorAbstraction) ?? ""
        if options.configuresLibvirt, host.exists(HostSetupPaths.appArmorAbstraction),
            !rules.split(whereSeparator: \.isNewline).contains(where: { $0 == HostSetupFiles.appArmorRule })
        {
            let separator = rules.isEmpty || rules.hasSuffix("\n") ? "" : "\n"
            steps.append(
                HostSetupStep(
                    change: HostSetupChange(
                        id: "apparmor", summary: "Allow QEMU to read the config of Ceph volumes, in AppArmor's rules."),
                    group: .libvirt,
                    actions: [
                        .write(
                            rules + separator + HostSetupFiles.appArmorRule + "\n",
                            to: HostSetupPaths.localAppArmorAbstraction)
                    ]))
        }
        if let first = sockets.first, !sockets.contains(where: \.enabled) {
            steps.append(
                HostSetupStep(
                    change: HostSetupChange(
                        id: "libvirt-socket", summary: "Start \(first.name) now and at every boot.",
                        needsOperator: true),
                    group: .libvirt,
                    actions: [.run(SystemdHostAdapter.defaultExecutable, ["enable", "--now", first.name])]))
        }
        guard options.usesSystemd else { return steps }
        return steps + (await defaultNetworkSteps())
    }

    /// Strato doesn't use libvirt's own network, and it runs a DNS server on this host.
    private func defaultNetworkSteps() async -> [HostSetupStep] {
        let virsh = "/usr/bin/virsh"
        let system = ["-c", "qemu:///system"]
        guard let network = await host.output(virsh, system + ["net-info", "default"]),
            network.firstMatch(of: /(?m)^Autostart:\s+yes/) != nil
        else { return [] }
        var actions = [HostSetupAction.run(virsh, system + ["net-autostart", "--disable", "default"])]
        // A VM from outside Strato may use it, also while it is paused.
        let active = await host.output(virsh, system + ["list", "--name"])
        let isIdle = active?.trimmingCharacters(in: .whitespacesAndNewlines) == ""
        if isIdle, network.firstMatch(of: /(?m)^Active:\s+yes/) != nil {
            actions.append(.run(virsh, system + ["net-destroy", "default"]))
        }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "libvirt-default-network",
                    summary: "Stop starting libvirt's own network \"default\" at boot. Strato doesn't use it.",
                    interrupts: "VMs from outside Strato that use it have no network after this host's next reboot.",
                    needsOperator: true),
                group: .libvirt, actions: actions)
        ]
    }

    private func frrSteps() -> [HostSetupStep] {
        guard usesOVN, options.usesSystemd, config?.manageFRR != false,
            let daemons = host.text(HostSetupPaths.frrDaemons),
            host.text("/etc/frr/frr.conf").map({ FRRConfigFile.isManaged($0) || FRRConfigFile.isUntouched($0) })
                ?? true
        else { return [] }
        let wanted = FRRDaemons.enabling(FRRSetup.enabledDaemons, in: daemons)
        guard wanted != daemons else { return [] }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "frr-daemons",
                    summary: "Turn on FRR's \(FRRSetup.enabledDaemons.joined(separator: ", ")) and restart FRR.",
                    interrupts: HostSetupService.interrupts(HostSetupService.frr), needsOperator: true),
                group: .frr, actions: [.write(wanted, to: HostSetupPaths.frrDaemons)],
                restarts: [HostSetupService.frr])
        ]
    }

    // MARK: - Strato's own programs

    private func programSteps() async -> [HostSetupStep] {
        var steps = await programStep(
            HostSoftwareCatalog.spireAgent, group: .spire, path: "\(options.binDirectory)/spire-agent",
            interrupts: HostSetupService.interrupts(HostSetupService.spire).map {
                $0 + " The SPIRE server has to be updated first."
            },
            needsOperator: true, restarts: [HostSetupService.spire])
        if usesOVN {
            steps += await programStep(
                HostSoftwareCatalog.tayga, group: .agent, path: "\(options.binDirectory)/tayga", arguments: ["--help"])
        }
        let coredns = "\(options.binDirectory)/coredns"
        // A path in the agent's config is the operator's own CoreDNS.
        if usesOVN, config?.resolver?.corednsBinaryPath ?? coredns == coredns {
            steps += await programStep(
                HostSoftwareCatalog.coredns, group: .agent, path: coredns, arguments: ["-version"])
        }
        if options.hasTelemetry {
            steps += await programStep(
                HostSoftwareCatalog.alloy, group: .telemetry, path: HostSetupPaths.alloy,
                restarts: [AlloyDependencyModule.service])
            steps += await programStep(
                HostSoftwareCatalog.spiffeHelper, group: .telemetry, path: "\(options.binDirectory)/spiffe-helper",
                arguments: ["-version"], restarts: [AlloyDependencyModule.helperService])
        }
        return steps + (await firecrackerSteps())
    }

    /// Each version has its own folder, so nothing that runs or is saved with an
    /// earlier one changes.
    private func firecrackerSteps() async -> [HostSetupStep] {
        let entry = HostSoftwareCatalog.firecracker
        guard options.hasSandboxes,
            let version = entry.release?.version, let wanted = SoftwareVersion(parsing: version),
            // A Firecracker that was here before, or that the config names, is the operator's.
            config?.firecrackerBinaryPath == nil,
            // The agent, which runs as root, also prefers the one in root's home.
            !(FirecrackerInstallations.hostDirectories + ["/root/.local/bin"])
                .contains(where: { host.exists("\($0)/firecracker") })
        else { return [] }
        let directory = FirecrackerInstallations.directory(ofVersion: version)
        var downloads: [HostSoftwareDownload] = []
        // The agent looks for firecracker, so it goes last.
        for program in ["jailer", "firecracker"]
        where await host.version(of: "\(directory)/\(program)") != wanted {
            guard
                let download = HostSoftwareDownload(
                    entry, version: version, architecture: architecture, versionArguments: ["--version"],
                    path: "\(directory)/\(program)", program: program)
            else { return [] }
            downloads.append(download)
        }
        guard !downloads.isEmpty else { return [] }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: entry.id,
                    summary: "Install Firecracker \(wanted) for sandboxes. The agent uses it from its next start.",
                    clears: entry.binaries.map { HostRequirementCheck.missingID($0, of: entry) }
                        + [HostRequirementCheck.versionID(of: entry)]),
                group: .agent, actions: downloads.map { .install($0) })
        ]
    }

    /// A newer version than the list's stays: someone put it there.
    private func programStep(
        _ entry: HostSoftwareCatalog.Entry, group: HostSetupStep.Group, path: String,
        arguments: [String] = ["--version"], interrupts: String? = nil, needsOperator: Bool = false,
        restarts: [String] = []
    ) async -> [HostSetupStep] {
        guard let version = options.chosenVersion(of: entry) ?? entry.release?.version,
            let wanted = SoftwareVersion(parsing: version)
        else { return [] }
        let name = entry.versionPolicy.software
        let installed = await host.version(of: path, arguments: arguments)
        if let installed, installed >= wanted { return [] }
        let summary = installed.map { "Update \(name) from \($0) to \(wanted)." } ?? "Install \(name) \(wanted)."
        let download = HostSoftwareDownload(
            entry, version: version, architecture: architecture, versionArguments: arguments, path: path)
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: entry.id, summary: summary.replacingOccurrences(of: " The ", with: " the "),
                    interrupts: interrupts ?? restarts.first.flatMap(HostSetupService.interrupts),
                    needsOperator: needsOperator,
                    conflict: download == nil
                        ? "\(HostSetupOptions.path) asks for \(name) \(version), and Strato has no checksum to check a "
                            + "download with. Install it at \(path) yourself, or remove that line."
                        : nil,
                    clears: entry.binaries.map { HostRequirementCheck.missingID($0, of: entry) }
                        + (entry.versionPolicy.incompatibility(of: wanted) == nil
                            ? [HostRequirementCheck.versionID(of: entry)] : [])),
                group: group, actions: download.map { [.install($0)] } ?? [],
                restarts: options.usesSystemd ? restarts : [])
        ]
    }

    // MARK: - Services

    private func agentUnitSteps(libvirtSocket: String?) -> [HostSetupStep] {
        let path = HostSetupPaths.unit(HostSetupPaths.agentUnit)
        // Without it, something else runs the agent.
        guard options.usesSystemd, host.isRegularFile(path), let text = host.text(path),
            let run = HostSettingsText(text).value(of: "ExecStart")
        else { return [] }
        return unitSteps(
            HostSetupPaths.agentUnit, group: .agent,
            wanted: HostSetupFiles.agentUnit(
                run: run, repository: options[.repository] ?? HostSetupOptions.defaultRepository,
                libvirtSocket: libvirtSocket,
                usesOVN: usesOVN), restarts: false)
    }

    private func spireUnitSteps() -> [HostSetupStep] {
        unitSteps(
            HostSetupService.spire, group: .spire,
            wanted: HostSetupFiles.spireUnit(binDirectory: options.binDirectory))
    }

    /// What a unit lacks. Settings that someone changed or added stay.
    ///
    /// - Parameter restarts: Whether the service restarts to use new settings.
    private func unitSteps(
        _ unit: String, group: HostSetupStep.Group, wanted: String, restarts: Bool = true
    ) -> [HostSetupStep] {
        let path = HostSetupPaths.unit(unit)
        guard let text = host.text(path) else {
            // Its service may still run without the file.
            return [
                HostSetupStep(
                    change: HostSetupChange(
                        id: unit, summary: "Create \(path) and start the service.",
                        interrupts: restarts ? HostSetupService.interrupts(unit) : nil,
                        needsOperator: restarts && HostSetupService.needsOperator(unit)),
                    group: group,
                    actions: [.write(wanted, to: path)], restarts: restarts ? [unit] : [])
            ]
        }
        let missing = HostSettingsText(([text] + host.unitDropIns(unit)).joined(separator: "\n"))
            .missing(from: HostSettingsText(wanted), lists: HostSetupFiles.unitLists)
        guard !missing.isEmpty else { return [] }
        // The other sections only say when a service starts.
        let restart = restarts && missing.contains { $0.section == "Service" }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: unit, summary: Self.adding(missing, to: path),
                    interrupts: restart ? HostSetupService.interrupts(unit) : nil,
                    needsOperator: restart && HostSetupService.needsOperator(unit)),
                group: group, actions: [.write(HostSettingsText.adding(missing, to: text), to: path)],
                restarts: restart ? [unit] : [])
        ]
    }

    private static func adding(_ settings: [HostSettingsText.Setting], to path: String) -> String {
        "Add \(settings.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")) to \(path)."
    }

    // MARK: - Telemetry

    private func telemetrySteps() -> [HostSetupStep] {
        var steps: [HostSetupStep] = []
        var alloyConfig = host.text(HostSetupPaths.alloyConfig)
        // First, because it moves the directory that the others write to.
        if host.text(HostSetupPaths.unit(AlloyDependencyModule.oldService)).map(AlloyDependencyModule.isOurs(unitFile:))
            == true
        {
            let (step, movedConfig) = oldAlloyStep(hasConfig: alloyConfig != nil)
            steps.append(step)
            alloyConfig = alloyConfig ?? movedConfig
        } else {
            steps += unitSteps(AlloyDependencyModule.service, group: .telemetry, wanted: HostSetupFiles.alloyUnit)
        }
        steps += helperConfigSteps()
        steps += unitSteps(
            AlloyDependencyModule.helperService, group: .telemetry,
            wanted: HostSetupFiles.helperUnit(binDirectory: options.binDirectory))
        guard let alloyConfig else { return steps + [newAlloyConfigStep()] }

        let addsReceiver = Self.takesAgentReceiver(alloyConfig)
        let hasReceiver = addsReceiver || alloyConfig.contains(#"otelcol.receiver.otlp "strato_agent""#)
        let tellsAgent = hasReceiver && !saysWhereAgentMetricsGo()
        guard addsReceiver || tellsAgent else { return steps }
        var actions: [HostSetupAction] = []
        if addsReceiver {
            actions.append(.write(alloyConfig, to: "\(HostSetupPaths.alloyConfig).before-agent-metrics"))
            actions.append(
                .write(alloyConfig + "\n" + HostSetupFiles.alloyAgentReceiver, to: HostSetupPaths.alloyConfig))
        }
        if tellsAgent { actions.append(agentDropIn) }
        steps.append(
            HostSetupStep(
                change: HostSetupChange(
                    id: "agent-metrics",
                    summary: addsReceiver
                        ? "Collect the agent's own metrics through Alloy."
                        : "Have the agent send its own metrics to Alloy.",
                    interrupts: addsReceiver ? HostSetupService.interrupts(AlloyDependencyModule.service) : nil),
                group: .telemetry, actions: actions, restarts: addsReceiver ? [AlloyDependencyModule.service] : []))
        return steps
    }

    private var agentDropIn: HostSetupAction {
        .write(HostSetupFiles.agentTelemetryDropIn, to: "\(HostSetupPaths.agentDropIns)/50-telemetry.conf")
    }

    /// Earlier installers ran Strato's Alloy under the names that Grafana's
    /// package uses.
    ///
    /// - Returns: Also the config that it moves, if that is Strato's.
    private func oldAlloyStep(hasConfig: Bool) -> (HostSetupStep, movedConfig: String?) {
        let old = AlloyDependencyModule.oldService
        var actions: [HostSetupAction] = [
            .run(
                SystemdHostAdapter.defaultExecutable, ["disable", "--now", old], undo: ["enable", "--now", old])
        ]
        var moved: String?
        if let config = host.text(HostSetupPaths.oldAlloyConfig),
            config.contains("// Written by install.sh") || config.contains("/ingest/metrics")
        {
            // With its data comes what it has read of the journal so far.
            actions.append(.move(HostSetupPaths.oldAlloyData, to: HostSetupPaths.alloyData))
            if !hasConfig {
                let text = config.replacingOccurrences(
                    of: "\(HostSetupPaths.oldAlloyData)/", with: "\(HostSetupPaths.alloyData)/")
                actions.append(.write(text, to: HostSetupPaths.alloyConfig))
                actions.append(
                    .move(HostSetupPaths.oldAlloyConfig, to: "\(HostSetupPaths.oldAlloyConfig).moved-to-strato"))
                moved = text
            }
        }
        actions.append(.write(HostSetupFiles.alloyUnit, to: HostSetupPaths.unit(AlloyDependencyModule.service)))
        // Last, because a run after an interrupted one knows by it that there is something to move.
        actions.append(.delete(HostSetupPaths.unit(old)))
        let step = HostSetupStep(
            change: HostSetupChange(
                id: "alloy-service",
                summary: "Move Strato's Alloy from \(old) to \(AlloyDependencyModule.service), so that this host can "
                    + "run another Alloy.",
                interrupts: HostSetupService.interrupts(AlloyDependencyModule.service)),
            group: .telemetry, actions: actions, restarts: [AlloyDependencyModule.service])
        return (step, moved)
    }

    private func helperConfigSteps() -> [HostSetupStep] {
        let path = HostSetupPaths.helperConfig
        let wanted = HostSetupFiles.helperConfig
        // Root-only: spiffe-helper writes the node's private key here.
        let certificates = HostSetupAction.createDirectory("\(HostSetupPaths.alloyData)/certs", permissions: 0o700)
        let summary: String
        let text: String
        if let current = host.text(path) {
            // Where older releases kept Alloy's files.
            let outdated = ["cert_dir": Set(["\"\(HostSetupPaths.oldAlloyData)/certs\""])]
            let missing = HostSettingsText(current).missing(from: HostSettingsText(wanted), outdated: outdated)
            guard !missing.isEmpty else { return [] }
            summary = Self.adding(missing, to: path)
            text = HostSettingsText.adding(missing, to: current, separator: " = ", outdated: outdated)
        } else {
            summary = "Create \(path)."
            text = wanted
        }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: "spiffe-helper-config", summary: summary,
                    interrupts: HostSetupService.interrupts(AlloyDependencyModule.helperService)),
                group: .telemetry, actions: [certificates, .write(text, to: path, permissions: 0o600)],
                restarts: [AlloyDependencyModule.helperService])
        ]
    }

    private func newAlloyConfigStep() -> HostSetupStep {
        var change = HostSetupChange(
            id: "alloy-config", summary: "Create \(HostSetupPaths.alloyConfig).",
            interrupts: HostSetupService.interrupts(AlloyDependencyModule.service))
        var actions: [HostSetupAction] = []
        if let ingest = ingestURL, let name = agentName {
            actions.append(
                .write(
                    HostSetupFiles.alloyConfig(ingest: ingest, agentName: name), to: HostSetupPaths.alloyConfig))
            if !saysWhereAgentMetricsGo() { actions.append(agentDropIn) }
        } else {
            change.conflict =
                "This host doesn't say which agent it runs or which control plane it belongs to. Run Strato's "
                + "installer again."
        }
        return HostSetupStep(
            change: change, group: .telemetry, actions: actions, restarts: [AlloyDependencyModule.service])
    }

    /// Where the control plane takes metrics: next to where the agent connects.
    private var ingestURL: String? {
        if let chosen = options[.ingestURL] { return chosen }
        guard let url = config?.controlPlaneURL.prefix(while: { $0 != "?" }) else { return nil }
        let origin = url.hasSuffix("/agent/ws") ? url.dropLast("/agent/ws".count) : url
        // wss becomes https, and ws http.
        return origin.hasPrefix("ws") ? "http" + origin.dropFirst("ws".count) : String(origin)
    }

    private var agentName: String? {
        let run = host.text(HostSetupPaths.unit(HostSetupPaths.agentUnit)).map(HostSettingsText.init)?
            .value(of: "ExecStart")
        if let name = run?.firstMatch(of: /--agent-id[ =](\S+)/)?.output.1 { return String(name) }
        let saved = host.text(HostSetupPaths.agentName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return saved?.isEmpty == false ? saved : nil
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
        return host.unitDropIns(HostSetupPaths.agentUnit).contains { $0.contains("TELEMETRY_OTLP_ENDPOINT=") }
    }
}

/// The installer writes these files on every host, and only the installer can:
/// they depend on the host's enrollment.
struct HostSetupIncomplete: Error, Equatable, CustomStringConvertible {
    let missing: String

    var description: String { "\(missing) is missing. Run Strato's installer again to set this host up" }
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
