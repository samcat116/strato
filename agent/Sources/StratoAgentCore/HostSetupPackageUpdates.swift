import Foundation
import StratoShared

/// A service from the host's packages that the network of VMs depends on. The
/// installer takes these out of Ubuntu's automatic updates, so their updates are
/// steps of setting the host up, and an operator picks the moment.
struct HostNetworkService: Sendable {
    let entry: HostSoftwareCatalog.Entry
    /// What restarts to use a new version.
    let unit: String
    /// Each daemon writes its process id here, in a file with its own name.
    let pidFiles: [String]

    /// In the order in which they are updated.
    static let all = [ovs, ovn, frr]

    static let ovs = HostNetworkService(
        entry: HostSoftwareCatalog.ovs, unit: HostSetupService.ovs,
        pidFiles: ["/run/openvswitch/ovs-vswitchd.pid", "/run/openvswitch/ovsdb-server.pid"])

    static let ovn = HostNetworkService(
        entry: HostSoftwareCatalog.ovnHost, unit: HostSetupService.ovn,
        pidFiles: ["/run/ovn/ovn-controller.pid"])

    static let frr = HostNetworkService(
        entry: HostSoftwareCatalog.frr, unit: HostSetupService.frr,
        pidFiles: ["watchfrr", "mgmtd", "zebra", "staticd", "bgpd", "bfdd", "vrrpd"].map { "/run/frr/\($0).pid" })
}

/// A package that the host has and that can be updated.
struct HostPackageUpdate: Equatable, Sendable {
    let name: String
    let installed: String
    let available: String
    /// Whether a security update is among the versions in between.
    var fixesSecurity: Bool
}

extension HostSetupPlanner {
    /// Without systemd, Strato can't make a service use a new version.
    var updatesNetworkPackages: Bool { options.installsPackages && options.usesSystemd && usesOVN }

    /// Newer packages of the services that VMs' networks depend on, and services
    /// that still run what an earlier update replaced.
    func packageUpdateSteps() async -> [HostSetupStep] {
        guard updatesNetworkPackages else { return [] }
        var updates = await host.packageUpdates(
            for: HostNetworkService.all.flatMap(\.entry.packages).map(\.name))
        var unlisted: [HostPackageUpdate] = []
        for var update in await unlistedPackageUpdates() {
            if let known = updates.firstIndex(where: { $0.name == update.name }) {
                guard await host.isVersion(updates[known].available, olderThan: update.available) else { continue }
                // It has the fixes of the versions before it.
                update.fixesSecurity = updates.remove(at: known).fixesSecurity
            }
            unlisted.append(update)
        }
        updates += unlisted
        // Somebody wants to keep these as they are.
        let held = updates.isEmpty ? [] : await host.heldPackages()
        var steps: [HostSetupStep] = []
        for service in HostNetworkService.all {
            let ours = service.entry.packages.compactMap { package in updates.first { $0.name == package.name } }
            if let first = ours.first, !ours.contains(where: { held.contains($0.name) }),
                let step = await updateStep(service, main: first, updates: ours, unlisted: unlisted)
            {
                steps.append(step)
            } else if host.runsReplacedProgram(service) {
                steps.append(Self.restartStep(service))
            }
        }
        return steps
    }

    /// - Parameter unlisted: Updates from Strato's source that apt doesn't know yet.
    /// - Returns: nil when apt keeps the update back, as Ubuntu does while only
    ///   some hosts get it.
    private func updateStep(
        _ service: HostNetworkService, main: HostPackageUpdate, updates: [HostPackageUpdate],
        unlisted: [HostPackageUpdate]
    ) async -> HostSetupStep? {
        let names = updates.map(\.name)
        let options = ["--only-upgrade"]
        let isUnlisted = unlisted.contains(main)
        let simulation =
            isUnlisted
            // Packages from one source need each other in the same version.
            ? .possible(updated: unlisted.map(\.name), removed: [])
            : await host.simulateInstalling(names, recommended: true, options: options)
        var interrupts = HostSetupService.interrupts(service.unit) ?? ""
        // Also what apt updates with these. If this fails, all of it goes back.
        var all = names
        if case .possible(let updated, _) = simulation {
            guard updated.contains(main.name) else { return nil }
            let others = updated.filter { !names.contains($0) }
            if !others.isEmpty {
                interrupts += " This also updates \(others.joined(separator: ", "))."
                all += others
            }
            if others.contains("ovn-central") {
                interrupts += " That is the site's central OVN service, so update the site's other hosts first."
            } else if service.unit == HostSetupService.ovn {
                interrupts += " Update the site's central OVN service only after all of its hosts."
            }
        }
        let name = service.entry.versionPolicy.software
        let fixesSecurity = updates.contains(where: \.fixesSecurity)
        let version = SoftwareVersion(parsing: main.available)
        let fits = version.map { service.entry.versionPolicy.incompatibility(of: $0) == nil } == true
        return HostSetupStep(
            change: HostSetupChange(
                id: "\(service.entry.id)-update",
                summary: "\(fixesSecurity ? "Install a security update of" : "Update") \(name): "
                    + "\(main.installed) to \(main.available)"
                    + (HostPackageSource.versions[main.name] == main.available
                        ? ", from Strato's package source." : "."),
                interrupts: interrupts, needsOperator: true,
                conflict: Self.conflict(simulation, names: names, options: options),
                clears: fits ? [HostRequirementCheck.versionID(of: service.entry)] : [],
                updatesPackages: true, fixesSecurity: fixesSecurity),
            group: HostSetupService.group(of: service.unit),
            // With its version, apt says so when it can't get one that it doesn't know.
            actions: [
                .updatePackages(
                    isUnlisted ? updates.map { "\($0.name)=\($0.available)" } : names, all: all)
            ],
            // One that is stopped stays stopped.
            restarts: host.isRunning(service) ? [service.unit] : [])
    }

    private static func restartStep(_ service: HostNetworkService) -> HostSetupStep {
        HostSetupStep(
            change: HostSetupChange(
                id: "restart-\(service.unit)",
                summary: "Restart \(service.entry.versionPolicy.software), which still runs the version from before "
                    + "its last update.",
                interrupts: HostSetupService.interrupts(service.unit), needsOperator: true, updatesPackages: true),
            group: HostSetupService.group(of: service.unit), actions: [], restarts: [service.unit])
    }

    /// What keeps apt from doing this, if anything.
    static func conflict(
        _ simulation: HostSetupHost.PackageSimulation, names: [String], options: [String] = []
    ) -> String? {
        switch simulation {
        case .refused:
            "apt can't install \(names.count == 1 ? "it" : "them"). To see why, run: sudo "
                + (["apt-get", "install", "--simulate"] + options + names).joined(separator: " ")
        case .possible(_, let removed) where !removed.isEmpty:
            "apt would remove \(removed.joined(separator: ", ")) for this. If this host can do without, "
                + "install the packages yourself."
        case .possible: nil
        }
    }
}

extension HostSetupHost {
    /// The ones of `packages` that the host has in an older version than apt
    /// would install. Without apt there are none.
    func packageUpdates(for packages: [String]) async -> [HostPackageUpdate] {
        guard let policy = await output("/usr/bin/apt-cache", ["policy"] + packages) else { return [] }
        return Self.packageUpdates(in: policy)
    }

    /// Reads what `apt-cache policy` prints. It lists the versions of a package
    /// with the newest one first, `***` at the installed one, and below each
    /// version where it is from.
    static func packageUpdates(in policy: String) -> [HostPackageUpdate] {
        var updates: [HostPackageUpdate] = []
        var (name, installed, candidate) = ("", "", "")
        /// From the candidate down to the installed version.
        var (isBetween, fixesSecurity) = (false, false)
        for line in policy.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ")
            guard let first = words.first else { continue }
            if !line.hasPrefix(" ") {
                (name, installed, candidate) = (String(first.dropLast()), "", "")
                (isBetween, fixesSecurity) = (false, false)
            } else if first == "Installed:" {
                installed = String(words.last ?? "")
            } else if first == "Candidate:" {
                candidate = String(words.last ?? "")
            } else if first == "***" {
                // Below it are older versions.
                if isBetween, candidate != installed {
                    updates.append(
                        .init(name: name, installed: installed, available: candidate, fixesSecurity: fixesSecurity))
                }
                isBetween = false
            } else if line.hasPrefix("     "), !line.hasPrefix("      ") {
                if first == candidate[...] { isBetween = true }
            } else if isBetween, words.contains(where: { $0.contains("-security/") }) {
                fixesSecurity = true
            }
        }
        return updates
    }

    /// The packages that somebody told apt to leave alone.
    func heldPackages() async -> Set<String> {
        let list = await output("/usr/bin/apt-mark", ["showhold"]) ?? ""
        // `name:architecture` for one that isn't the host's own.
        return Set(list.split(whereSeparator: \.isNewline).map { String($0.prefix { $0 != ":" }) })
    }

    /// The versions of the ones of `packages` that are installed. The name says the
    /// architecture where a package can be there for several.
    func installedVersions(of packages: [String]) async -> [(name: String, version: String)]? {
        await output("/usr/bin/dpkg-query", ["-W", "-f", #"${binary:Package}\t${Version}\n"#] + packages)?
            .split(whereSeparator: \.isNewline).compactMap { line in
                let fields = line.split(separator: "\t")
                return fields.count == 2 ? (String(fields[0]), String(fields[1])) : nil
            }
    }

    /// When apt last got its lists. In whole seconds, so that the control plane
    /// sees no change where there is none.
    func packagesCheckedAt() -> Date? {
        func date(_ path: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: root + path))?[.modificationDate] as? Date
        }
        // Ubuntu writes these only after a success. The lists themselves also
        // change when only a part of them arrived.
        let successes = ["update-success-stamp", "update-stamp"].compactMap { date("/var/lib/apt/periodic/\($0)") }
        return (successes.max() ?? date("/var/lib/apt/lists"))
            .map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    // MARK: - Running programs

    func isRunning(_ service: HostNetworkService) -> Bool { !runningPrograms(service).isEmpty }

    /// Whether a daemon still runs a program that isn't on the disk anymore. An
    /// update replaces the file, and Ubuntu's security updates mostly keep the
    /// version that the program prints, so that doesn't tell.
    func runsReplacedProgram(_ service: HostNetworkService) -> Bool {
        runningPrograms(service).contains { $0.hasSuffix(Self.replaced) }
    }

    private static let replaced = " (deleted)"

    /// The programs of the daemons that run, as Linux names them.
    private func runningPrograms(_ service: HostNetworkService) -> [String] {
        runningDaemons(service).map(\.program)
    }

    /// The daemons that run, by their files with the process id.
    func runningDaemons(_ service: HostNetworkService) -> [(pidFile: String, program: String)] {
        service.pidFiles.compactMap { file in
            guard let pid = text(file)?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty,
                let program = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(root)/proc/\(pid)/exe")
            else { return nil }
            // Another process can have the number of a daemon that is gone.
            let name = (file as NSString).lastPathComponent.dropLast(".pid".count)
            return program.hasSuffix("/\(name)") || program.hasSuffix("/\(name)\(Self.replaced)")
                ? (file, program) : nil
        }
    }
}
