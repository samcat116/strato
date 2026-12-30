import Foundation

/// The host that is looked at: its files and what its programs print.
struct HostSetupHost: Sendable {
    /// Goes in front of every path. Empty except in tests.
    var root = ""
    /// Runs a program and returns what it printed, or nil when it isn't there,
    /// failed or took too long.
    var output: @Sendable (_ executable: String, _ arguments: [String]) async -> String?

    static let current = HostSetupHost { executable, arguments in
        guard FileManager.default.isExecutableFile(atPath: executable),
            let command = try? BoundedHostCommand(
                executable: executable, arguments: arguments, timeout: .seconds(20),
                // The list of installed packages is the longest.
                outputLimitBytes: 8 * 1024 * 1024,
                // What programs print is read, so it must not be translated.
                environment: ["LC_ALL": "C"]),
            let result = try? await NodeDependencyCommandExecutor().execute(command), result.terminationStatus == 0
        else { return nil }
        return result.combinedOutput
    }

    func text(_ path: String) -> String? { try? String(contentsOfFile: root + path, encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root + path) }

    /// Whether `path` is a file of its own. On NixOS, what looks like the
    /// installer's file is a link into the store.
    func isRegularFile(_ path: String) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: root + path)
        return attributes?[.type] as? FileAttributeType == .typeRegular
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

    /// The version that a program prints about itself, or nil when it isn't
    /// installed or doesn't say.
    func version(of executable: String, arguments: [String] = ["--version"]) async -> SoftwareVersion? {
        guard let text = await output(executable, arguments),
            let match = text.firstMatch(of: /\d+\.\d+(\.\d+)*/)
        else { return nil }
        return SoftwareVersion(parsing: String(match.output.0))
    }
}
