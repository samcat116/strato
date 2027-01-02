import Foundation
import StratoShared

/// A Firecracker on this host, with the jailer from the same release.
public struct FirecrackerInstallation: Equatable, Sendable {
    public let binaryPath: String
    public let jailerPath: String

    public init(binaryPath: String, jailerPath: String) {
        self.binaryPath = binaryPath
        self.jailerPath = jailerPath
    }

    init(directory: String) {
        self.init(binaryPath: directory + "/firecracker", jailerPath: directory + "/jailer")
    }
}

/// Every Firecracker that this host has.
///
/// A snapshot only loads in a Firecracker with the same state format, and nearly
/// every release changes that. So Strato installs each version in its own folder
/// and keeps the earlier ones: new sandboxes use ``main``, and a saved one goes
/// on in the version that saved it.
public struct FirecrackerInstallations: Sendable {
    /// Has a folder for each version.
    public static let stratoDirectory = "/usr/local/lib/strato/firecracker"
    /// Where a host's own Firecracker is. Strato uses that one and never replaces it.
    static let hostDirectories = ["/usr/local/bin", "/usr/bin"]

    /// The one that everything new uses.
    public let main: FirecrackerInstallation
    private let directory: String
    private let hostDirectories: [String]

    public init(main: FirecrackerInstallation) {
        self.init(main: main, directory: Self.stratoDirectory, hostDirectories: Self.hostDirectories)
    }

    init(main: FirecrackerInstallation, directory: String, hostDirectories: [String] = []) {
        self.main = main
        self.directory = directory
        self.hostDirectories = hostDirectories
    }

    /// The folder of one version that Strato installed.
    static func directory(ofVersion version: String) -> String { "\(stratoDirectory)/\(version)" }

    /// The program that Strato installed: this release's version, or else the
    /// newest one. Nil when there is none.
    static func installedBinary(
        preferring version: String? = HostSoftwareCatalog.firecracker.release?.version,
        in directory: String = stratoDirectory
    ) -> String? {
        let versions = versions(in: directory)
        return (versions.first { $0 == version } ?? versions.first).map { "\(directory)/\($0)/firecracker" }
    }

    /// The versions that are there, newest first.
    private static func versions(in directory: String) -> [String] {
        let files = FileManager.default
        return ((try? files.contentsOfDirectory(atPath: directory)) ?? [])
            .compactMap { name in SoftwareVersion(parsing: name).map { (name, $0) } }
            .filter { files.isExecutableFile(atPath: "\(directory)/\($0.0)/firecracker") }
            .sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// The Firecracker that can load a snapshot.
    ///
    /// - Parameters:
    ///   - version: The one that took it, if that was written down. A snapshot
    ///     from another host comes without it.
    ///   - statePath: The microVM state file of the snapshot.
    /// - Throws: ``SandboxRuntimeError/snapshotNeedsFirecracker(version:installed:)``
    ///   when this host has none. Ask before the sandbox that runs now is stopped.
    public func loading(snapshotFrom version: String?, statePath: String) async throws -> FirecrackerInstallation {
        let wanted = version.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }
        let installations = [main] + otherInstallations()
        if let wanted {
            for installation in installations
            where await HypervisorProbe.firecrackerVersion(binaryPath: installation.binaryPath) == wanted {
                return installation
            }
        }
        var isCertain = true
        for installation in installations {
            switch await Self.reads(statePath, with: installation.binaryPath) {
            case true?: return installation
            case false?: break
            case nil: isCertain = false
            }
        }
        guard isCertain, let installed = await HypervisorProbe.firecrackerVersion(binaryPath: main.binaryPath) else {
            throw SandboxRuntimeError.hostCapabilityUnknown(
                "could not ask every Firecracker here whether it can load this snapshot")
        }
        throw SandboxRuntimeError.snapshotNeedsFirecracker(version: wanted, installed: installed)
    }

    /// Why this host couldn't load what Firecracker `version` saves. Nil also when
    /// that isn't certain: ``loading(snapshotFrom:statePath:)`` decides once there
    /// is a snapshot.
    public func obstacle(toLoadingFrom version: String) async -> SandboxRuntimeError? {
        var installed: [String] = []
        for installation in [main] + otherInstallations() {
            guard let found = await HypervisorProbe.firecrackerVersion(binaryPath: installation.binaryPath)
            else { return nil }
            if found == version { return nil }
            installed.append(found)
        }
        guard FirecrackerSnapshotFeatures.canLoad(snapshotFrom: version, with: installed) == false else { return nil }
        return .snapshotNeedsFirecracker(version: version, installed: installed[0])
    }

    /// The version of every Firecracker here that can load a snapshot, the main
    /// one first. One that didn't answer is `unknown`, so that nobody takes the
    /// list for a complete one.
    public func installedVersions() async -> [String] {
        var versions: [String] = []
        for installation in [main] + otherInstallations() {
            let version = await HypervisorProbe.firecrackerVersion(binaryPath: installation.binaryPath) ?? "unknown"
            if !versions.contains(version) { versions.append(version) }
        }
        return versions
    }

    private func otherInstallations() -> [FirecrackerInstallation] {
        let strato = Self.versions(in: directory).map { "\(directory)/\($0)" }
        return
            (strato.compactMap { installation(in: $0, mayAddName: true) }
            + hostDirectories.compactMap { installation(in: $0, mayAddName: false) })
            .filter { $0 != main }
    }

    /// Jails are named after the program, so one with another name would look for
    /// a sandbox in the wrong place. When the main program has a name of its own,
    /// the ones in Strato's folder get that name too. It has to be a hard link,
    /// because the jailer follows a symbolic one to the old name.
    private func installation(in directory: String, mayAddName: Bool) -> FirecrackerInstallation? {
        let files = FileManager.default
        let original = FirecrackerInstallation(directory: directory)
        let named = FirecrackerInstallation(
            binaryPath: "\(directory)/\((main.binaryPath as NSString).lastPathComponent)",
            jailerPath: original.jailerPath)
        guard named.binaryPath != named.jailerPath else { return nil }
        if mayAddName, named != original, !files.contentsEqual(atPath: original.binaryPath, andPath: named.binaryPath) {
            let link = "\(named.binaryPath).\(UUID().uuidString)"
            try? files.linkItem(atPath: original.binaryPath, toPath: link)
            _ = rename(link, named.binaryPath)
            try? files.removeItem(atPath: link)
        }
        guard files.isExecutableFile(atPath: named.binaryPath), files.isExecutableFile(atPath: named.jailerPath)
        else { return nil }
        return named
    }

    /// Whether a Firecracker has the state format of a snapshot, or nil when it
    /// couldn't be asked. Firecracker can only describe a state file that it can
    /// also read.
    private static func reads(_ statePath: String, with binaryPath: String) async -> Bool? {
        func ask(_ arguments: [String]) async -> ProcessResult? {
            try? await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: binaryPath), arguments: arguments,
                timeout: HypervisorProbe.versionProbeTimeout)
        }
        guard let own = await ask(["--snapshot-version"]), let state = await ask(["--describe-snapshot", statePath])
        else { return nil }
        guard let own = format(in: own), let format = format(in: state) else { return false }
        return format.major == own.major && format <= own
    }

    private static func format(in answer: ProcessResult) -> SoftwareVersion? {
        guard answer.terminationStatus == 0,
            let line = String(decoding: answer.standardOutput, as: UTF8.self).split(whereSeparator: \.isNewline).first
        else { return nil }
        return SoftwareVersion(parsing: String(line))
    }
}
