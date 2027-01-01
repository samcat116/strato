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
    ///   - version: The one that took it, if that was written down.
    ///   - statePath: The microVM state file of the snapshot.
    /// - Throws: ``SandboxRuntimeError/snapshotNeedsFirecracker(version:installed:)``
    ///   when this host has none. Ask before the sandbox that runs now is stopped.
    public func loading(snapshotFrom version: String?, statePath: String) async throws -> FirecrackerInstallation {
        let wanted = version.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }
        let others = otherInstallations()
        if let wanted {
            for installation in [main] + others
            where await HypervisorProbe.firecrackerVersion(binaryPath: installation.binaryPath) == wanted {
                return installation
            }
        }
        for installation in [main] + others where await Self.reads(statePath, with: installation.binaryPath) {
            return installation
        }
        guard let wanted else { return main }
        guard let installed = await HypervisorProbe.firecrackerVersion(binaryPath: main.binaryPath) else {
            throw SandboxRuntimeError.hostCapabilityUnknown(
                "could not read the Firecracker version, so whether it can load this snapshot is unknown")
        }
        throw SandboxRuntimeError.snapshotNeedsFirecracker(version: wanted, installed: installed)
    }

    /// Jails are named after the program, so one with another name would look for
    /// a sandbox in the wrong place.
    private func otherInstallations() -> [FirecrackerInstallation] {
        let name = (main.binaryPath as NSString).lastPathComponent
        let directories = Self.versions(in: directory).map { "\(directory)/\($0)" } + hostDirectories
        return directories.map(FirecrackerInstallation.init(directory:)).filter {
            $0 != main && ($0.binaryPath as NSString).lastPathComponent == name
                && FileManager.default.isExecutableFile(atPath: $0.binaryPath)
                && FileManager.default.isExecutableFile(atPath: $0.jailerPath)
        }
    }

    /// Whether a Firecracker has the state format of a snapshot. Firecracker can
    /// only describe a state file that it can also read.
    private static func reads(_ statePath: String, with binaryPath: String) async -> Bool {
        guard let format = await output(binaryPath, ["--describe-snapshot", statePath]),
            let own = await output(binaryPath, ["--snapshot-version"])
        else { return false }
        return format.major == own.major && format <= own
    }

    private static func output(_ binaryPath: String, _ arguments: [String]) async -> SoftwareVersion? {
        guard
            let result = try? await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: binaryPath), arguments: arguments,
                timeout: HypervisorProbe.versionProbeTimeout),
            result.terminationStatus == 0,
            let line = String(decoding: result.standardOutput, as: UTF8.self).split(whereSeparator: \.isNewline).first
        else { return nil }
        return SoftwareVersion(parsing: String(line))
    }
}
