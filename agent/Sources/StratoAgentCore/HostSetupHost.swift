import Foundation

/// The host that is set up: its files, and the programs that look at it and
/// change it.
struct HostSetupHost: Sendable {
    /// Goes in front of every path. Empty except in tests.
    var root = ""
    /// Runs a program and returns what it printed, or nil when it isn't there,
    /// failed or took too long.
    var output: @Sendable (_ executable: String, _ arguments: [String]) async -> String?
    /// Runs a program that changes something. Throws what it printed when it failed.
    var run: @Sendable (_ executable: String, _ arguments: [String]) async throws -> Void = { _, _ in }
    var download: @Sendable (_ url: URL, _ path: String) async throws -> Void = { _, _ in }
    /// The checksum of a download. Replaced only in tests, whose releases aren't
    /// the real ones.
    var sha256: @Sendable (_ path: String) throws -> String = { try FileHashing.sha256Hex(ofFileAt: $0) }
    /// The user that a file belongs to. Replaced only in tests, which don't run as root.
    var owner: @Sendable (_ path: String) -> Int? = { path in
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.ownerAccountID] as? NSNumber)?.intValue
    }

    static let current = HostSetupHost(
        output: { executable, arguments in
            guard FileManager.default.isExecutableFile(atPath: executable),
                let result = try? await execute(executable, arguments, timeout: .seconds(20)),
                result.terminationStatus == 0 || NAT64.isVersionHelp(result, arguments: arguments)
            else { return nil }
            return result.combinedOutput
        },
        run: { executable, arguments in
            // Installing packages takes the longest.
            let result = try await execute(executable, arguments, timeout: .seconds(1800))
            guard result.terminationStatus == 0 else {
                throw HostCommandFailure(
                    command: ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " "),
                    output: result.combinedOutput)
            }
        }, download: AgentUpdater.defaultDownload)

    private static func execute(
        _ executable: String, _ arguments: [String], timeout: Duration
    ) async throws -> ProcessResult {
        try await NodeDependencyCommandExecutor().execute(
            BoundedHostCommand(
                executable: executable, arguments: arguments, timeout: timeout,
                // The list of installed packages is the longest.
                outputLimitBytes: 8 * 1024 * 1024,
                // What programs print is read, so it must not be translated. And
                // nobody is there to answer the questions of a package.
                environment: ["LC_ALL": "C", "DEBIAN_FRONTEND": "noninteractive"]))
    }

    func text(_ path: String) -> String? { try? String(contentsOfFile: root + path, encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root + path) }

    /// The files that add to a systemd unit or change it, such as those of
    /// `systemctl edit`, in the order in which systemd reads them.
    func unitDropIns(_ unit: String) -> [String] {
        var files: [String: String] = [:]
        // A file in a later directory replaces one of the same name.
        for directory in ["/usr/lib", "/run", "/etc"].map({ "\($0)/systemd/system/\(unit).d" }) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root + directory)) ?? []
            where name.hasSuffix(".conf") {
                files[name] = text("\(directory)/\(name)")
            }
        }
        return files.sorted { $0.key < $1.key }.map(\.value)
    }

    /// Whether `path` is a file of its own. On NixOS, what looks like the
    /// installer's file is a link into the store.
    func isRegularFile(_ path: String) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: root + path)
        return attributes?[.type] as? FileAttributeType == .typeRegular
    }

    /// Whether `path` is a link, which something else put there.
    func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: root + path)) != nil
    }

    /// The names of what is in a directory. Empty when it isn't there.
    func entries(of directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root + directory)) ?? []).sorted()
    }

    /// The names of the installed packages, and the names they stand in for:
    /// Ubuntu installs `libglib2.0-0t64` for `libglib2.0-0`. Nil without dpkg.
    func installedPackages() async -> Set<String>? {
        guard
            let list = await output(
                "/usr/bin/dpkg-query", ["-W", "-f", #"${db:Status-Status}\t${Package}\t${Provides}\n"#])
        else { return nil }
        var names: Set<String> = []
        for line in list.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0] == "installed" else { continue }
            names.insert(String(fields[1]))
            for provided in fields[2].split(separator: ",") {
                if let name = provided.split(separator: " ").first { names.insert(String(name)) }
            }
        }
        return names
    }

    enum PackageSimulation: Equatable {
        /// `updated` and `removed` are packages that this host has.
        case possible(updated: [String], removed: [String])
        case refused
    }

    /// What installing `packages` would do to the ones that are there.
    func simulateInstalling(
        _ packages: [String], recommended: Bool, options: [String] = []
    ) async -> PackageSimulation {
        let arguments = Self.installArguments(packages, recommended: recommended, options: options)
        guard let plan = await output("/usr/bin/apt-get", ["--simulate"] + arguments) else { return .refused }
        var (updated, removed): ([String], [String]) = ([], [])
        for line in plan.split(whereSeparator: \.isNewline) {
            // `Inst frr [10.5.0] (10.5.1 Ubuntu:26.04 [amd64])`. A new package has
            // no version in front.
            let fields = line.split(separator: " ")
            guard fields.count >= 3 else { continue }
            if fields[0] == "Remv" {
                removed.append(String(fields[1]))
            } else if fields[0] == "Inst", fields[2].hasPrefix("[") {
                updated.append(String(fields[1]))
            }
        }
        return .possible(updated: updated, removed: removed)
    }

    static func installArguments(
        _ packages: [String], recommended: Bool, options: [String] = []
    ) -> [String] {
        ["-q", "install", "-y"] + (recommended ? [] : ["--no-install-recommends"]) + options + packages
    }

    /// The version that a program prints about itself, or nil when it isn't
    /// installed or doesn't say.
    func version(of executable: String, arguments: [String] = ["--version"]) async -> SoftwareVersion? {
        guard let text = await output(executable, arguments),
            let match = text.firstMatch(of: /\d+\.\d+(\.\d+)*/)
        else { return nil }
        return SoftwareVersion(parsing: String(match.output.0))
    }
}

/// A program that changes the host and failed.
struct HostCommandFailure: Error, Equatable, CustomStringConvertible {
    let command: String
    let output: String

    /// The end of the output, because that is where programs say what went wrong.
    var description: String {
        let lines = output.split(whereSeparator: \.isNewline).suffix(8).joined(separator: "\n")
        return lines.isEmpty ? "`\(command)` failed" : "`\(command)` failed:\n\(lines)"
    }
}
