import Foundation

/// A program of the host software list, from its own project's releases.
struct HostSoftwareDownload: Equatable, Sendable {
    /// Says what is in `archive` and how to check it.
    struct Asset: Equatable, Sendable {
        let url: URL
        let name: String
        /// The program's path in the archive.
        let member: String
        /// Where the project publishes the checksum, or nil when the list has it.
        let checksumURL: URL?
        let sha256: String?
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case download(String, reason: String)
        case noChecksum(String)
        case wrongChecksum(String)
        case unpacking(String, reason: String)
        case wrongProgram(String, wanted: SoftwareVersion)

        var description: String {
            switch self {
            case .download(let url, let reason): "\(url) couldn't be downloaded: \(reason)"
            case .noChecksum(let name): "the published checksums don't have one for \(name)"
            case .wrongChecksum(let name): "\(name) doesn't match its checksum, so it wasn't installed"
            case .unpacking(let name, let reason): "\(name) couldn't be unpacked: \(reason)"
            case .wrongProgram(let name, let wanted):
                "the program in \(name) doesn't run here, or isn't version \(wanted)"
            }
        }
    }

    let id: String
    let version: SoftwareVersion
    let asset: Asset
    let versionArguments: [String]
    /// Where the program goes.
    let path: String

    /// - Parameter program: The one to take from a release that has several.
    /// - Returns: nil when a download of `version` can't be checked.
    init?(
        _ entry: HostSoftwareCatalog.Entry, version: String, architecture: HostSoftwareCatalog.Architecture,
        versionArguments: [String], path: String, program: String? = nil
    ) {
        guard let parsed = SoftwareVersion(parsing: version),
            let release = HostSoftwareCatalog.release(of: entry, version: version),
            let asset = release.assets.first(where: { $0.architecture == architecture }),
            let base = URL(string: "\(release.repository)/releases/download/\(release.tag)/")
        else { return nil }
        let program = program ?? entry.id
        id = program
        self.version = parsed
        self.versionArguments = versionArguments
        self.path = path
        let member =
            switch entry.id {
            case HostSoftwareCatalog.spireAgent.id: "spire-\(version)/bin/spire-agent"
            case HostSoftwareCatalog.tayga.id: asset.name
            case HostSoftwareCatalog.firecracker.id:
                "release-v\(version)-\(architecture.gnu)/\(program)-v\(version)-\(architecture.gnu)"
            case HostSoftwareCatalog.alloy.id: "alloy-linux-\(architecture.go)"
            default: entry.id
            }
        self.asset = Asset(
            url: base.appendingPathComponent(asset.name), name: asset.name, member: member,
            checksumURL: asset.checksum.file.map(base.appendingPathComponent), sha256: asset.checksum.sha256)
    }

    /// Downloads, checks and unpacks the program into `directory`.
    ///
    /// - Returns: The path of the program, which has run once and said the right
    ///   version.
    func fetch(into directory: String, host: HostSetupHost) async throws -> String {
        let archive = "\(directory)/\(asset.name)"
        try await download(asset.url, to: archive, host: host)
        var expected = asset.sha256
        if let checksumURL = asset.checksumURL {
            let sums = "\(directory)/\(id).sha256"
            try await download(checksumURL, to: sums, host: host)
            expected = Self.checksum(of: asset.name, in: (try? String(contentsOfFile: sums, encoding: .utf8)) ?? "")
        }
        guard let expected else { throw Failure.noChecksum(asset.name) }
        guard try host.sha256(archive) == expected.lowercased() else {
            throw Failure.wrongChecksum(asset.name)
        }

        if archive != "\(directory)/\(asset.member)" {
            let (tool, arguments) =
                asset.name.hasSuffix(".zip")
                ? ("/usr/bin/unzip", ["-o", "-q", archive, asset.member, "-d", directory])
                // Root's tar would give the program to whoever built the release.
                : ("/usr/bin/tar", ["--no-same-owner", "-xzf", archive, "-C", directory, asset.member])
            do {
                try await host.run(tool, arguments)
            } catch {
                throw Failure.unpacking(asset.name, reason: "\(error)")
            }
        }
        let program = "\(directory)/\(asset.member)"
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program)
        guard await host.version(of: program, arguments: versionArguments) == version else {
            throw Failure.wrongProgram(asset.name, wanted: version)
        }
        return program
    }

    private func download(_ url: URL, to path: String, host: HostSetupHost) async throws {
        do {
            try await host.download(url, path)
        } catch {
            throw Failure.download(url.absoluteString, reason: "\(error)")
        }
    }

    /// The checksum of `name` in what `sha256sum` printed.
    static func checksum(of name: String, in sums: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // A `*` marks a file that was read as binary.
            guard fields.count == 2, fields[0].count == 64, fields[1].drop(while: { $0 == "*" }) == name else {
                continue
            }
            return String(fields[0])
        }
        return nil
    }
}
