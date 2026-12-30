import Foundation

/// What this build of the agent needs from the host and doesn't find there.
///
/// `strato-agent check-host` prints one of these. An agent that is about to be
/// replaced reads the one of its successor, so this format is a contract between
/// versions: add fields, but don't rename or remove them.
public struct HostRequirementReport: Codable, Sendable, Equatable {
    public struct Problem: Codable, Sendable, Hashable {
        /// Names what is wrong in the same way in every version, like `ovs/version`.
        public let id: String
        public let message: String

        public init(id: String, message: String) {
            self.id = id
            self.message = message
        }
    }

    public let schemaVersion: Int
    public let problems: [Problem]

    public init(problems: [Problem]) {
        schemaVersion = 1
        self.problems = problems
    }

    /// What only this report says, and `other` doesn't.
    func problems(notIn other: HostRequirementReport) -> [Problem] {
        let known = Set(other.problems.map(\.id))
        return problems.filter { !known.contains($0.id) }
    }
}

/// Compares ``HostSoftwareCatalog`` with a host.
public struct HostRequirementCheck: Sendable {
    /// How this host is set up, as far as it decides what the host needs.
    public struct Setup: Sendable {
        /// Whether VM networks run on OVN here.
        let usesOVN: Bool
        /// Whether FRR connects this host to its site.
        let usesFRR: Bool
        /// Whether the agent answers DNS for networks here.
        let usesResolver: Bool
        /// Configured paths of programs that the catalog lists by name.
        let configuredPaths: [String: String]
        #if os(Linux)
        static let platform = "linux"
        #else
        static let platform = "macos"
        #endif

        public init(
            usesOVN: Bool, usesFRR: Bool, usesResolver: Bool, configuredPaths: [String: String] = [:]
        ) {
            self.usesOVN = usesOVN
            self.usesFRR = usesFRR
            self.usesResolver = usesResolver
            self.configuredPaths = configuredPaths
        }

        /// - Parameter frrConfig: What `/etc/frr/frr.conf` contains, if it is there.
        public init(config: AgentConfig, firecrackerBinaryPath: String?, frrConfig: String?) {
            let usesOVN = (config.networkMode ?? AgentConfig.builtinDefaults.networkMode) == .ovn
            var paths: [String: String] = [:]
            paths["firecracker"] =
                firecrackerBinaryPath ?? config.firecrackerBinaryPath ?? AgentConfig.defaultFirecrackerBinaryPath
            paths["/usr/local/bin/coredns"] =
                config.resolver?.corednsBinaryPath ?? NetworkResolverDefaults.resolveBinaryPath(configured: nil)
            self.init(
                usesOVN: usesOVN,
                // A peered site has no links in the config, but a config from Strato.
                usesFRR: usesOVN
                    && (config.hostUplink?.links.isEmpty == false || frrConfig.map(FRRConfigFile.isManaged) == true),
                usesResolver: usesOVN && config.resolver?.enabled ?? true, configuredPaths: paths)
        }

        func needs(_ entry: HostSoftwareCatalog.Entry) -> Bool {
            switch entry.id {
            case HostSoftwareCatalog.frr.id: usesFRR
            case HostSoftwareCatalog.coredns.id: usesResolver
            case HostSoftwareCatalog.tayga.id: false  // Checked when the site requests translation.
            default:
                switch entry.installWhen {
                case .base: true
                case .ovn: usesOVN
                // Only some hosts have these, and the agent works without them.
                case .cephCluster, .telemetry, .sandboxGuest, .external: false
                }
            }
        }
    }

    /// The version of a program that the host runs, by the id in the catalog.
    /// Nil when it can't be read: that alone is no reason to refuse a host.
    public typealias VersionReader = @Sendable (_ id: String) async -> String?

    let software: [HostSoftwareCatalog.Entry]
    let setup: Setup
    let isExecutable: @Sendable (String) -> Bool
    let version: VersionReader

    init(
        software: [HostSoftwareCatalog.Entry], setup: Setup, isExecutable: @escaping @Sendable (String) -> Bool,
        version: @escaping VersionReader
    ) {
        self.software = software.filter { $0.platforms.contains(Setup.platform) }
        self.setup = setup
        self.isExecutable = isExecutable
        self.version = version
    }

    public init(setup: Setup, version: @escaping VersionReader) {
        self.init(
            software: HostSoftwareCatalog.document.software, setup: setup,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }, version: version)
    }

    public func run() async -> HostRequirementReport {
        var problems: [HostRequirementReport.Problem] = []
        for entry in software {
            let missing = missingBinaries(of: entry)
            if setup.needs(entry) {
                problems += missing.map { binary in
                    let name = (binary as NSString).lastPathComponent
                    return .init(
                        id: Self.missingID(binary, of: entry),
                        message: "\(name) is not installed (\(entry.versionPolicy.software))")
                }
            } else if entry.binaries.isEmpty || missing.count == entry.binaries.count || entry.installWhen == .ovn {
                // Nothing here uses it, so its version doesn't matter either. Networking
                // software can be installed all the same; Firecracker is used if it is.
                continue
            }
            guard entry.versionPolicy.minimum != nil,
                let version = await version(entry.id).flatMap(SoftwareVersion.init(parsing:)),
                let verdict = entry.versionPolicy.incompatibility(of: version)
            else { continue }
            problems.append(.init(id: Self.versionID(of: entry), message: verdict.message))
        }
        return HostRequirementReport(problems: problems)
    }

    /// What ``HostRequirementReport/Problem/id`` is for a program that isn't there.
    static func missingID(_ binary: String, of entry: HostSoftwareCatalog.Entry) -> String {
        "\(entry.id)/\((binary as NSString).lastPathComponent)"
    }

    /// And for one whose version doesn't fit.
    static func versionID(of entry: HostSoftwareCatalog.Entry) -> String { "\(entry.id)/version" }

    private func missingBinaries(of entry: HostSoftwareCatalog.Entry) -> [String] {
        let missing = entry.binaries.filter { binary in
            !candidates(for: binary).contains(where: isExecutable)
        }
        return entry.anyBinarySuffices && missing.count < entry.binaries.count ? [] : missing
    }

    /// Where a program can be. The usual directories come on top of `PATH`,
    /// which a service manager can cut down.
    private func candidates(for binary: String) -> [String] {
        if let path = setup.configuredPaths[binary] { return [path] }
        guard !binary.hasPrefix("/") else { return [binary] }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories =
            path.split(separator: ":").map(String.init) + [
                "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin", "/usr/lib/frr",
                "/usr/libexec/frr",
            ]
        return directories.map { "\($0)/\(binary)" }
    }
}

// MARK: - Asking the next version

/// What an agent can do for the one that replaces it, printed by
/// `strato-agent update-contract`.
///
/// An agent from before this contract doesn't know the command, and a later one
/// adds fields.
public struct AgentUpdateContract: Codable, Sendable, Equatable {
    /// Has `check-host`, which takes the options of `run`.
    public var checksHost: Bool
    /// Keeps ``AgentUpdateProgress``. The guard would take one that doesn't for an
    /// agent that never starts.
    public var recordsProgress: Bool
    /// Has `host setup --automatic --json`, which prints a ``HostSetupResult``.
    public var setsUpHost: Bool

    public static let current = AgentUpdateContract(checksHost: true, recordsProgress: true, setsUpHost: true)

    init(checksHost: Bool, recordsProgress: Bool, setsUpHost: Bool) {
        self.checksHost = checksHost
        self.recordsProgress = recordsProgress
        self.setsUpHost = setsUpHost
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        checksHost = try container.decodeIfPresent(Bool.self, forKey: .checksHost) ?? false
        recordsProgress = try container.decodeIfPresent(Bool.self, forKey: .recordsProgress) ?? false
        setsUpHost = try container.decodeIfPresent(Bool.self, forKey: .setsUpHost) ?? false
    }

    /// What an agent from before the contract offers.
    static let none = AgentUpdateContract(checksHost: false, recordsProgress: false, setsUpHost: false)
}

/// How the running agent has its successor check the host.
public struct AgentUpdateHostCheck: Sendable {
    /// The options that this agent was started with. The next one gets them too.
    let options: [String]
    /// What this agent already misses. An update doesn't make that worse, and can
    /// be what fixes it.
    let currentReport: @Sendable () async -> HostRequirementReport

    public init(options: [String], currentReport: @escaping @Sendable () async -> HostRequirementReport) {
        self.options = options
        self.currentReport = currentReport
    }
}
