import Foundation
import StratoShared

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Makes a host what the installer of this release would make of it (#1965).
///
/// Only what differs changes, so it can run again after a failure and does
/// nothing on a host that is up to date. Missing packages come first, because the
/// files that they bring decide what is left to do. Whatever can be found out
/// before any other change is: conflicts, downloads, and whether a program runs here.
///
/// The steps of one group succeed together. When one fails, or a service doesn't
/// come back, the files of the group are put back as they were and its services
/// restart with them. Earlier groups keep what they did.
public struct HostSetupInstaller: Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notSetUp
        case external
        case alreadyRunning
        /// Something is in the way of these.
        case conflicts([HostSetupChange])
        /// A download or a check failed.
        case notStarted(String)
        case failed(step: String, reason: String, wasUndone: Bool)

        public var description: String {
            switch self {
            case .notSetUp:
                "Strato's installer didn't set this host up. Run the installer first: see the Agents page"
            case .external:
                "\(HostSetupOptions.path) has mode = external, so another tool sets this host up. Strato changes "
                    + "nothing here"
            case .alreadyRunning: "this host is being set up already"
            case .conflicts(let changes):
                "stopped, because something is in the way:\n"
                    + changes.map { "- \($0.summary) \($0.conflict)" }.joined(separator: "\n")
            case .notStarted(let reason): reason
            case .failed(let step, let reason, let wasUndone):
                "this step failed: \(step)\n\(reason)\n"
                    + (wasUndone
                        ? "It was undone, and the steps before it stay. Run this again once that is fixed."
                        : "It couldn't be undone completely. Run this again once that is fixed.")
            }
        }
    }

    /// What stopped a run that had already done something, which stays.
    public struct Interrupted: Error, CustomStringConvertible {
        public let done: [HostSetupChange]
        public let reason: any Error

        public var description: String { "\(reason)" }
    }

    /// Which steps to do.
    public enum Scope: Sendable {
        case everything
        /// Only what no VM and nobody else notices, which Strato may do without
        /// an operator. Leaves out what something is in the way of, too: nobody is
        /// there to clear it.
        case automatic
    }

    private let host: HostSetupHost
    private let architecture: HostSoftwareCatalog.Architecture
    /// Of this agent, whose list is applied.
    private let version: String
    private let log: @Sendable (String) -> Void
    private let pollInterval: Duration

    /// Whether this process may change the host. An agent can also run as
    /// somebody else than root, on a host that its operator set up.
    public static var canChangeThisHost: Bool { geteuid() == 0 }

    /// - Parameter log: Gets one line for everything that happens.
    public init(version: String, log: @escaping @Sendable (String) -> Void) {
        self.init(host: .current, architecture: .current, version: version, pollInterval: .seconds(1), log: log)
    }

    init(
        host: HostSetupHost, architecture: HostSoftwareCatalog.Architecture, version: String,
        pollInterval: Duration, log: @escaping @Sendable (String) -> Void
    ) {
        self.host = host
        self.architecture = architecture
        self.version = version
        self.pollInterval = pollInterval
        self.log = log
    }

    // MARK: - The plan

    /// What would change. Changes nothing. Empty on a host of another tool.
    public func plan() async throws -> HostSetupReport {
        guard let planner = try await HostSetupPlanner.planner(for: host, architecture: architecture) else {
            throw Failure.notSetUp
        }
        var report = await planner.report()
        // The control plane previews an update with this plan, and has to know who
        // will make the changes.
        report.makesChanges = Self.canChangeThisHost
        return report
    }

    /// The plan for a run that nobody watches.
    ///
    /// - Returns: nil on a host that the installer didn't set up, or not
    ///   completely. Its agent works all the same, so that is no reason to keep it
    ///   from being updated. The Agents page shows it.
    /// - Throws: When the written down choices can't be read. Nobody knows then
    ///   whether Strato may change this host.
    public func automaticPlan() async throws -> HostSetupReport? {
        do {
            return try await plan()
        } catch let error where error as? Failure == .notSetUp || error is HostSetupIncomplete {
            log("Leaving this host as it is: \(error)")
            return nil
        }
    }

    /// Gets apt's current lists, without which it can't find newer packages.
    public func refreshPackageLists() async {
        do {
            try await host.run("/usr/bin/apt-get", ["-q", "update"])
        } catch {
            log("Going on with the package lists that this host has. \(error)")
        }
    }

    private func planner() async throws -> HostSetupPlanner {
        guard let planner = try await HostSetupPlanner.planner(for: host, architecture: architecture) else {
            throw Failure.notSetUp
        }
        guard planner.options.mode == .managed else { throw Failure.external }
        return planner
    }

    private func steps(_ scope: Scope) async throws -> [HostSetupStep] {
        let steps = await (try await planner()).steps().filter {
            scope == .everything || (!$0.change.needsOperator && $0.change.optionalConflict == nil)
        }
        let conflicts = steps.map(\.change).filter { $0.optionalConflict != nil }
        guard conflicts.isEmpty else { throw Failure.conflicts(conflicts) }
        return steps
    }

    // MARK: - Doing it

    /// - Returns: The steps that were done.
    /// - Throws: ``Failure``, or ``Interrupted`` once a step is done.
    public func run(_ scope: Scope) async throws -> [HostSetupChange] {
        // Before the lock, so that a host that isn't Strato's gets no new files.
        _ = try await planner()
        let lock = try await lock(scope)
        defer { withExtendedLifetime(lock) {} }

        var done: [HostSetupChange] = []
        do {
            try await carryOut(scope, done: &done)
        } catch let error where !done.isEmpty {
            throw Interrupted(done: done, reason: error)
        }
        return done
    }

    private func carryOut(_ scope: Scope, done: inout [HostSetupChange]) async throws {
        var steps = try await steps(scope)
        let addsPackageSource = steps.contains { $0.change.id == HostPackageSource.stepID }
        if addsPackageSource || steps.contains(where: { $0.group == .packages }) {
            done += try await apply(steps.filter { $0.group == .protection }, programs: [:], scope)
            // What apt finds there decides what is left to do, and so do the files
            // that the packages bring. A host that can't reach the source can do
            // without, until an operator updates these packages.
            if addsPackageSource { await refreshPackageLists() }
            done += try await apply(steps.filter { $0.group == .packages }, programs: [:], scope)
            steps = try await self.steps(scope).filter { $0.group != .packages }
        }

        let workspaces = Workspaces(host: host)
        defer { workspaces.remove() }
        let programs = try await prepare(
            steps, in: workspaces, orElse: done.isEmpty ? "Nothing was changed" : "Nothing else was changed")
        for group in HostSetupStep.Group.allCases {
            done += try await apply(steps.filter { $0.group == group }, programs: programs, scope)
        }
        // With steps left for an operator, this isn't the setup of this release yet.
        // A newer package from Ubuntu isn't part of a release.
        if await (try await planner()).steps().allSatisfy(\.change.updatesPackages) {
            try recordVersion(try await planner().options)
        }
    }

    /// An operator hears at once that somebody else is at it. Strato waits, because
    /// an operator can be reading the plan or installing packages.
    private func lock(_ scope: Scope) async throws -> HostSetupLock {
        for _ in 0..<(scope == .automatic ? 600 : 1) {
            if let lock = try HostSetupLock(host: host) { return lock }
            try await Task.sleep(for: pollInterval)
        }
        throw Failure.alreadyRunning
    }

    private func recordVersion(_ options: HostSetupOptions) throws {
        guard options.appliedVersion != version || !host.exists(HostSetupOptions.path) else { return }
        let text = HostSettingsText.setting(
            HostSetupOptions.Key.appliedVersion.rawValue, to: version,
            in: host.text(HostSetupOptions.path) ?? options.text)
        _ = try host.replaceFile(HostSetupOptions.path, with: Data(text.utf8), permissions: 0o644)
    }

    /// Downloads and checks everything first, because these are what fails most.
    ///
    /// - Parameter outcome: What a failure here means for the host.
    /// - Returns: The new programs by the path that they go to.
    private func prepare(
        _ steps: [HostSetupStep], in workspaces: Workspaces, orElse outcome: String
    ) async throws -> [String: String] {
        var programs: [String: String] = [:]
        for case .install(let download) in steps.flatMap(\.actions) {
            log("Downloading \(download.asset.name)")
            do {
                programs[download.path] = try await download.fetch(
                    into: try workspaces.directory(for: download), host: host)
            } catch {
                throw Failure.notStarted("\(outcome), because \(error)")
            }
        }
        for case .updatePackages(let updates, _) in steps.flatMap(\.actions) {
            log("Downloading \(updates.joined(separator: ", "))")
            do {
                try await updatePackages(updates, ["--only-upgrade", "--download-only"])
            } catch {
                throw Failure.notStarted("\(outcome). \(error)")
            }
        }
        if steps.contains(where: { $0.group == .ovs }), host.exists(HostSetupPaths.ownServicePolicy),
            host.exists(HostSetupPaths.servicePolicy),
            host.text(HostSetupPaths.servicePolicy) != HostSetupFiles.servicePolicy
        {
            throw Failure.notStarted(
                "\(outcome), because an interrupted run left \(HostSetupPaths.ownServicePolicy), and there is a new "
                    + "\(HostSetupPaths.servicePolicy) too. Delete the one that this host doesn't need")
        }
        if steps.contains(where: { $0.restarts.contains(HostSetupService.frr) }) {
            _ = try await frrState(orElse: outcome)
        }
        // Without its database a new one can't be told from one that doesn't work.
        if steps.contains(where: { $0.restarts.contains(HostSetupService.ovn) }), host.isRunning(.ovn),
            await !isOVNConnected()
        {
            throw Failure.notStarted(
                "\(outcome), because ovn-controller isn't connected to the site's OVN database. Fix that first: "
                    + "journalctl -u ovn-controller")
        }
        guard steps.contains(where: { $0.restarts.contains(HostSetupService.spire) }) else { return programs }
        if let (path, new) = programs.first(where: { $0.key.hasSuffix("/spire-agent") }) {
            // A node whose certificate has expired can't attest again after a
            // restart, and that must not look like a failed update.
            let isRunning = host.exists(path) && host.exists(HostSetupPaths.unit(HostSetupService.spire))
            if isRunning, await !isSPIREHealthy(path) {
                throw Failure.notStarted(
                    "\(outcome), because spire-agent isn't healthy. Fix that first: "
                        + "journalctl -u spire-agent. A host that was offline for too long needs its credentials renewed"
                )
            }
            do {
                try await host.run(new, ["validate", "-config", host.root + HostSetupPaths.spireConfig])
            } catch {
                throw Failure.notStarted(
                    "\(outcome), because the new spire-agent refuses its config. \(error)")
            }
        }
        return programs
    }

    /// - Returns: What was done.
    private func apply(
        _ steps: [HostSetupStep], programs: [String: String], _ scope: Scope
    ) async throws -> [HostSetupChange] {
        guard !steps.isEmpty else { return [] }
        let restarts = steps.flatMap(\.restarts).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            // Alloy needs the files that spiffe-helper writes.
            .sorted { $0 == AlloyDependencyModule.helperService && $1 != $0 }
        // From before the change, because a version that doesn't work can't say
        // what has to come back, also after undoing it.
        var frr = restarts.contains(HostSetupService.frr) ? try await frrState(orElse: "FRR stays as it is") : nil
        var record = HostSetupRecord.read(from: host)
        let owed = record.unfinishedRestarts
        // Written first: nothing else shows that a service still has to restart,
        // when this process ends in between.
        record.unfinishedRestarts = owed + restarts.filter { !owed.contains($0) }
        if !restarts.isEmpty { try record.save(to: host) }

        let newUnits = restarts.filter { HostSetupService.isStratos($0) && !host.exists(HostSetupPaths.unit($0)) }
        var undo: [Undo] = []
        var restarted: [String] = []
        var current = steps[0]
        do {
            for step in steps {
                current = step
                log(step.change.summary)
                for action in step.actions {
                    // apt can stop halfway.
                    if case .updatePackages(_, let all) = action { undo.append(try await downgrade(all)) }
                    undo += try await perform(action, programs: programs)
                }
            }
            if steps.contains(where: \.changesUnits) { try await systemctl("daemon-reload") }
            for unit in restarts {
                current = steps.last { $0.restarts.contains(unit) } ?? current
                log("Restarting \(unit)")
                restarted.append(unit)
                // apt can wait for minutes, and a session can come up meanwhile.
                if unit == HostSetupService.frr, let peers = await bgpPeers() { frr?.peers.formUnion(peers) }
                try await restart(unit, frr: frr)
            }
        } catch {
            log("Undoing this, because it failed")
            for unit in newUnits where restarted.contains(unit) { try? await systemctl("disable", "--now", unit) }
            let wasUndone = await rollBack(undo, restarts: restarted.filter { !newUnits.contains($0) }, frr: frr)
            if wasUndone {
                record.unfinishedRestarts = owed
                try? record.save(to: host)
            }
            throw Failure.failed(step: current.change.summary, reason: "\(error)", wasUndone: wasUndone)
        }

        for path in steps.flatMap(\.actions).compactMap(\.replacedProgram) { host.deleteFile(path + ".prev") }
        record.unfinishedRestarts.removeAll(where: restarts.contains)
        for step in steps {
            record.add(
                .init(
                    at: Date(), id: step.change.id, summary: step.change.summary, version: version,
                    automatic: scope == .automatic))
        }
        try record.save(to: host)
        return steps.map(\.change)
    }

    // MARK: - Actions

    private typealias Undo = @Sendable () async throws -> Void

    /// - Returns: What takes the action back, in the order in which it was done.
    private func perform(_ action: HostSetupAction, programs: [String: String]) async throws -> [Undo] {
        let host = host
        switch action {
        case .write(let text, let path, let permissions):
            let previous = try host.replaceFile(path, with: Data(text.utf8), permissions: permissions)
            return [{ try host.restore(previous, at: path) }]
        case .createDirectory(let path, let permissions):
            // An empty directory does no harm, so it stays.
            try host.createDirectory(path, permissions: permissions)
            return []
        case .move(let source, let destination):
            guard try host.move(source, to: destination) else { return [] }
            return [{ _ = try host.move(destination, to: source) }]
        case .delete(let path):
            guard let previous = try host.contents(of: path) else { return [] }
            host.deleteFile(path)
            return [{ try host.restore(previous, at: path) }]
        case .install(let download):
            guard let program = programs[download.path] else {
                throw HostCommandFailure(command: "install \(download.id)", output: "It wasn't downloaded.")
            }
            return [try host.replaceProgram(download.path, with: program)]
        case .installPackages(let names, let recommended):
            try await host.run(
                "/usr/bin/apt-get",
                // Ubuntu's own updates may hold the lock for a moment.
                ["-o", "DPkg::Lock::Timeout=300"] + HostSetupHost.installArguments(names, recommended: recommended))
            return []
        case .updatePackages(let updates, let all):
            try await holdingBackRestarts(of: all) { try await updatePackages(updates) }
            return []
        case .run(let executable, let arguments, let undo):
            try await host.run(executable, arguments)
            guard let undo else { return [] }
            return [
                {
                    // It can be about a unit whose file was just put back.
                    try await host.run(SystemdHostAdapter.defaultExecutable, ["daemon-reload"])
                    try await host.run(executable, undo)
                }
            ]
        }
    }

    private func updatePackages(_ names: [String], _ options: [String] = ["--only-upgrade"]) async throws {
        try await host.run(
            "/usr/bin/env",
            // needrestart would restart services by itself.
            ["NEEDRESTART_SUSPEND=1", "\(HostSetupFiles.servicePolicyVariable)=1", "/usr/bin/apt-get"]
                + ["-o", "DPkg::Lock::Timeout=300"]
                // Strato and operators edit config files such as FRR's. dpkg would
                // ask about those, which `DEBIAN_FRONTEND` doesn't prevent.
                + ["-o", "Dpkg::Options::=--force-confdef", "-o", "Dpkg::Options::=--force-confold"]
                + HostSetupHost.installArguments(names, recommended: true, options: options))
    }

    /// Goes back to the versions that are there now. An earlier group may have
    /// updated some of these packages, and that stays.
    private func downgrade(_ names: [String]) async throws -> Undo {
        guard let installed = await host.installedVersions(of: names), !installed.isEmpty else {
            throw HostCommandFailure(command: "dpkg-query -W", output: "It doesn't say which versions are installed.")
        }
        return {
            try await holdingBackRestarts(of: names) {
                try await updatePackages(installed.map { "\($0.name)=\($0.version)" }, ["--allow-downgrades"])
            }
        }
    }

    /// Keeps the scripts of Open vSwitch's packages from restarting it, because
    /// it loads another version in a gentler way afterwards.
    private func holdingBackRestarts(of packages: [String], _ work: () async throws -> Void) async throws {
        let (path, own) = (HostSetupPaths.servicePolicy, HostSetupPaths.ownServicePolicy)
        // Also what an interrupted run left.
        func restore() throws {
            if host.text(path) == HostSetupFiles.servicePolicy { host.deleteFile(path) }
            _ = try host.move(own, to: path)
        }
        try restore()
        guard packages.contains(HostSoftwareCatalog.ovs.packages[0].name) else { return try await work() }
        _ = try host.move(path, to: own)
        do {
            _ = try host.replaceFile(path, with: Data(HostSetupFiles.servicePolicy.utf8), permissions: 0o755)
            try await work()
        } catch {
            try? restore()
            throw error
        }
        try restore()
    }

    /// Puts everything back in the opposite order, and carries on when a part
    /// of it fails.
    ///
    /// - Returns: Whether all of it worked.
    private func rollBack(_ undo: [Undo], restarts: [String], frr: FRRState?) async -> Bool {
        var worked = true
        func attempt(_ work: () async throws -> Void) async {
            do {
                try await work()
            } catch {
                worked = false
                log("\(error)")
            }
        }
        for step in undo.reversed() { await attempt(step) }
        guard !undo.isEmpty || !restarts.isEmpty else { return worked }
        await attempt { try await systemctl("daemon-reload") }
        for unit in restarts { await attempt { try await restart(unit, frr: frr) } }
        return worked
    }

    // MARK: - Services

    private func systemctl(_ arguments: String...) async throws {
        try await host.run(SystemdHostAdapter.defaultExecutable, arguments)
    }

    /// Restarts a service and waits until it works.
    ///
    /// - Parameter frr: What FRR has to have again afterwards.
    private func restart(_ unit: String, frr: FRRState?) async throws {
        switch unit {
        case HostSetupService.spire:
            try await systemctl("enable", unit)
            // strato-agent.service requires this one, so an ordinary restart would
            // restart the agent too. The agent has no need for that: it keeps its
            // certificate and connection, and finds the new spire-agent by itself.
            try? await systemctl("reset-failed", unit)
            try await systemctl("--job-mode=ignore-dependencies", "restart", unit)
            let program = "\(try await planner().options.binDirectory)/spire-agent"
            try await wait(for: unit, polls: 30) { await isSPIREHealthy(program) }
        case _ where HostSetupService.libvirt.contains(unit):
            // One that isn't running reads its config when something connects.
            try await systemctl("try-restart", unit)
            try await wait(for: unit, polls: 15) {
                await host.output("/usr/bin/virsh", ["-c", "qemu:///system", "version", "--daemon"]) != nil
            }
        case HostSetupService.ovs: try await reloadOpenVSwitch()
        case HostSetupService.ovn:
            // Its package did it already, unless something went wrong. The new one
            // takes a moment to connect.
            if host.isRunning(.ovn), !host.runsReplacedProgram(.ovn),
                (try? await wait(for: unit, polls: 30) { await isOVNConnected() }) != nil
            {
                return
            }
            // A plain stop would take the VMs' network away.
            _ = await host.output("/usr/bin/ovn-appctl", ["-t", "ovn-controller", "exit", "--restart"])
            try? await systemctl("reset-failed", unit)
            try await systemctl("restart", unit)
            try await wait(for: unit, polls: 60) { await isOVNConnected() }
        case HostSetupService.frr:
            try await restartAndWatch(unit)
            // The unit counts as running while one of its daemons doesn't.
            try await wait(for: unit, polls: 30) {
                (frr?.daemons ?? []).isSubset(of: host.runningDaemons(.frr).map(\.pidFile))
                    && !host.runsReplacedProgram(.frr)
            }
            try await wait(for: unit, polls: 120) { await (frr?.peers ?? []).isSubset(of: bgpPeers() ?? []) }
        default: try await restartAndWatch(unit)
        }
    }

    private func restartAndWatch(_ unit: String) async throws {
        try await systemctl("enable", unit)
        try? await systemctl("reset-failed", unit)
        try await systemctl("restart", unit)
        // A service that refuses its config starts first, and then stops.
        for _ in 0..<5 {
            try await Task.sleep(for: pollInterval)
            guard await isActive(unit) else { throw notRunning(unit) }
        }
    }

    /// What FRR has running.
    private struct FRRState {
        /// The files with their process ids.
        let daemons: Set<String>
        /// The BGP neighbors with a session.
        var peers: Set<String>
    }

    /// - Parameter outcome: What it means for the host when FRR doesn't answer.
    private func frrState(orElse outcome: String) async throws -> FRRState {
        guard let peers = await bgpPeers() else {
            throw Failure.notStarted(
                "\(outcome), because FRR doesn't say which BGP sessions it has. Nobody could tell whether they come "
                    + "back. Fix that first: journalctl -u frr")
        }
        return FRRState(daemons: Set(host.runningDaemons(.frr).map(\.pidFile)), peers: peers)
    }

    /// The BGP neighbors that this host has a session with, or nil when FRR
    /// doesn't say. Without a running `bgpd` there are none.
    private func bgpPeers() async -> Set<String>? {
        guard host.runningDaemons(.frr).contains(where: { $0.pidFile.hasSuffix("/bgpd.pid") }) else { return [] }
        // vtysh can print warnings around the JSON.
        guard let text = await host.output(FRRHost.vtysh, ["-c", "show bgp vrf all summary json"]),
            let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
            let sessions = try? FRRSession.parse(Data(text[start...end].utf8))
        else { return nil }
        return Set(sessions.filter(\.isEstablished).map(\.peer))
    }

    /// Loads the version on the disk. A reload keeps the rules that carry the
    /// VMs' traffic, and a restart loses them until OVN has sent them again.
    private func reloadOpenVSwitch() async throws {
        let unit = HostSetupService.ovs
        if await !isOVSCurrent() {
            do {
                try await systemctl("reload", unit)
                try await wait(for: unit, polls: 15) { await isOVSCurrent() }
            } catch {
                log("Open vSwitch can't reload, so it restarts. \(error)")
                try? await systemctl("reset-failed", unit)
                try await systemctl("restart", unit)
                try await wait(for: unit, polls: 30) { await isOVSCurrent() }
            }
        }
        // The reload sets this while it puts the rules back. Left behind by one
        // that failed, it would keep new rules out.
        try await host.run(
            "/usr/bin/ovs-vsctl",
            ["--timeout=10", "--if-exists", "remove", "Open_vSwitch", ".", "other_config", "flow-restore-wait"])
    }

    private func isOVSCurrent() async -> Bool {
        guard host.isRunning(.ovs), !host.runsReplacedProgram(.ovs) else { return false }
        // Only the switch itself answers this one.
        return await host.output("/usr/bin/ovs-appctl", ["-T", "5", "-t", "ovs-vswitchd", "version"]) != nil
    }

    private func isOVNConnected() async -> Bool {
        let status = await host.output("/usr/bin/ovn-appctl", ["-t", "ovn-controller", "connection-status"])
        return status?.trimmingCharacters(in: .whitespacesAndNewlines) == "connected"
    }

    private func wait(for unit: String, polls: Int, until condition: () async -> Bool) async throws {
        for _ in 0..<polls {
            if await condition() { return }
            try await Task.sleep(for: pollInterval)
        }
        throw notRunning(unit)
    }

    private func notRunning(_ unit: String) -> HostCommandFailure {
        HostCommandFailure(
            command: "systemctl restart \(unit)", output: "\(unit) doesn't work. See: journalctl -u \(unit)")
    }

    private func isActive(_ unit: String) async -> Bool {
        let state = await host.output(SystemdHostAdapter.defaultExecutable, ["show", unit, "--property=ActiveState"])
        return state.map(HostSettingsText.init)?.value(of: "ActiveState") == "active"
    }

    private func isSPIREHealthy(_ program: String) async -> Bool {
        await host.output(program, ["healthcheck", "-socketPath", HostSetupPaths.spireSocket]) != nil
    }
}

/// Where downloads wait until they are installed: a hidden directory beside the
/// program, so that putting it in place is a rename and can't stop halfway.
private final class Workspaces {
    private static let prefix = ".strato-host-setup-"
    private let host: HostSetupHost
    private var paths: [String] = []

    init(host: HostSetupHost) { self.host = host }

    func directory(for download: HostSoftwareDownload) throws -> String {
        let parent = host.root + (download.path as NSString).deletingLastPathComponent
        let files = FileManager.default
        try files.createDirectory(atPath: parent, withIntermediateDirectories: true)
        // What an interrupted run left. This one holds the lock.
        for name in try files.contentsOfDirectory(atPath: parent) where name.hasPrefix(Self.prefix) {
            let path = "\(parent)/\(name)"
            if !paths.contains(path) { try? files.removeItem(atPath: path) }
        }
        let path = "\(parent)/\(Self.prefix)\(download.id)"
        paths.append(path)
        try files.createDirectory(
            atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return path
    }

    func remove() { for path in paths { try? FileManager.default.removeItem(atPath: path) } }
}

extension HostSetupStep {
    /// Whether systemd has to read its unit files again.
    fileprivate var changesUnits: Bool {
        actions.contains { action in
            switch action {
            case .write(_, let path, _), .delete(let path): path.hasPrefix("/etc/systemd/system/")
            default: false
            }
        }
    }
}

extension HostSetupAction {
    /// The program whose previous version isn't needed after a success.
    /// spire-agent's stays, because its operators may want to go back later.
    fileprivate var replacedProgram: String? {
        guard case .install(let download) = self, download.id != HostSoftwareCatalog.spireAgent.id else { return nil }
        return download.path
    }
}
