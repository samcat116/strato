import Foundation

/// How this host was set up: the choices that the installer's options made, and
/// the release whose list of host software was last applied.
///
/// `install.sh` writes this file and reads it when it runs again, so it is plain
/// `key = value` lines that a shell can read. Both write only the lines they
/// know and keep the others, which can be from a newer release.
public struct HostSetupOptions: Equatable, Sendable {
    public static let path = "/etc/strato/host-setup.conf"

    public enum Mode: String, Sendable {
        /// Strato installs and updates what this host needs.
        case managed
        /// Another tool, such as NixOS or Ansible, does. Strato only checks.
        case external
    }

    static let defaultRepository = "samcat116/strato"

    enum Key: String, CaseIterable {
        case mode
        case networkMode = "network_mode"
        case binDirectory = "bin_dir"
        case packages
        case libvirtConfig = "libvirt_config"
        case systemd
        case cephCluster = "ceph_cluster"
        case sandboxGuest = "sandbox_guest"
        case guestIdentity = "guest_identity"
        case telemetry
        case trustBundle = "trust_bundle"
        case ingestURL = "ingest_url"
        case repository
        case spireVersion = "spire_version"
        case alloyVersion = "alloy_version"
        case spiffeHelperVersion = "spiffe_helper_version"
        case appliedVersion = "applied_version"
    }

    public enum ReadError: Error, Equatable, CustomStringConvertible {
        case notASetting(String)
        case notYesOrNo(key: String, value: String)
        case unknownValue(key: String, value: String)

        public var description: String {
            switch self {
            case .notASetting(let line): "\(HostSetupOptions.path) has a line without a setting: \(line)"
            case .notYesOrNo(let key, let value):
                "\(key) in \(HostSetupOptions.path) must be yes or no, and is \"\(value)\""
            case .unknownValue(let key, let value):
                "\(key) in \(HostSetupOptions.path) has the unknown value \"\(value)\""
            }
        }
    }

    private(set) var values: [String: String] = [:]

    init() {}

    /// - Throws: ``ReadError`` when a line can't be understood. A host whose
    ///   choices are unknown must not be changed by guessing them.
    init(parsing text: String) throws {
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let equals = line.firstIndex(of: "=") else { throw ReadError.notASetting(line) }
            values[line[..<equals].trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        if let mode = self[.mode], Mode(rawValue: mode) == nil {
            throw ReadError.unknownValue(key: Key.mode.rawValue, value: mode)
        }
        if let network = self[.networkMode], NetworkMode(rawValue: network) == nil {
            throw ReadError.unknownValue(key: Key.networkMode.rawValue, value: network)
        }
        for key in [
            Key.packages, .libvirtConfig, .systemd, .cephCluster, .sandboxGuest, .guestIdentity, .telemetry,
            .trustBundle,
        ] {
            if let value = self[key], !["yes", "no"].contains(value) {
                throw ReadError.notYesOrNo(key: key.rawValue, value: value)
            }
        }
    }

    subscript(key: Key) -> String? {
        get { values[key.rawValue].flatMap { $0.isEmpty ? nil : $0 } }
        set { values[key.rawValue] = newValue }
    }

    private func isYes(_ key: Key, otherwise: Bool) -> Bool { self[key].map { $0 == "yes" } ?? otherwise }

    // What a missing line means is the installer's default.
    public var mode: Mode { self[.mode].flatMap(Mode.init) ?? .managed }
    var networkMode: NetworkMode { self[.networkMode].flatMap(NetworkMode.init) ?? .ovn }
    var binDirectory: String { self[.binDirectory] ?? "/usr/local/bin" }
    var installsPackages: Bool { isYes(.packages, otherwise: true) }
    var configuresLibvirt: Bool { isYes(.libvirtConfig, otherwise: true) }
    var usesSystemd: Bool { isYes(.systemd, otherwise: true) }
    var isCephClusterHost: Bool { isYes(.cephCluster, otherwise: false) }
    /// Telemetry reads journald and runs as services, so it takes systemd.
    var hasTelemetry: Bool { usesSystemd && isYes(.telemetry, otherwise: true) }
    /// The release that last set this host up, or nil when it is not known.
    public var appliedVersion: String? { self[.appliedVersion] }

    /// A version that the operator chose over the one in the list.
    func chosenVersion(of entry: HostSoftwareCatalog.Entry) -> String? {
        switch entry.id {
        case HostSoftwareCatalog.spireAgent.id: self[.spireVersion]
        case HostSoftwareCatalog.alloy.id: self[.alloyVersion]
        case HostSoftwareCatalog.spiffeHelper.id: self[.spiffeHelperVersion]
        default: nil
        }
    }
}

extension HostSetupOptions {
    /// Works the choices out on a host that was set up before they were written
    /// down. `install.sh` does the same in `derive_choices`.
    ///
    /// - Returns: nil unless the installer set this host up.
    static func derived(from host: HostSetupHost) async -> HostSetupOptions? {
        guard host.isRegularFile(HostSetupPaths.agentConfig), let config = host.text(HostSetupPaths.agentConfig),
            let spire = host.text(HostSetupPaths.spireConfig)
        else { return nil }
        let spireSettings = HostSettingsText(spire)
        // A SPIRE agent that something else configured has no join token.
        guard spireSettings.value(of: "join_token") != nil else { return nil }

        var options = HostSetupOptions()
        func set(_ key: Key, _ value: Bool) { options[key] = value ? "yes" : "no" }
        options[.mode] = Mode.managed.rawValue
        options[.networkMode] = HostSettingsText(config).value(of: "network_mode") ?? NetworkMode.ovn.rawValue

        let spireUnit = host.text(HostSetupPaths.unit("spire-agent.service")).map(HostSettingsText.init)
        let binary = spireUnit?.value(of: "ExecStart")?.split(separator: " ").first.map(String.init)
        options[.binDirectory] = binary.map { ($0 as NSString).deletingLastPathComponent } ?? "/usr/local/bin"
        set(.systemd, spireUnit != nil)

        let packages = await host.installedPackages() ?? []
        set(.packages, packages.contains("libvirt-daemon-system"))
        let qemu = host.text(HostSetupPaths.qemuConfig)
        set(.libvirtConfig, qemu.map { HostSettingsText($0).value(of: "user") == "root" } ?? true)
        set(.cephCluster, packages.contains("cephadm"))
        set(.sandboxGuest, host.exists(HostSetupPaths.sandboxGuest))
        set(.guestIdentity, spireSettings.value(of: "admin_socket_path") != nil)
        set(.trustBundle, spireSettings.value(of: "trust_bundle_path") != nil)
        // The programs are installed before the services, so an installation that
        // stopped in between still counts.
        set(
            .telemetry,
            host.exists(HostSetupPaths.unit(AlloyDependencyModule.service)) || host.exists(HostSetupPaths.alloy)
                || host.text(HostSetupPaths.unit(AlloyDependencyModule.oldService))
                    .map(AlloyDependencyModule.isOurs(unitFile:)) ?? false
        )
        let documentation = host.text(HostSetupPaths.unit(HostSetupPaths.agentUnit)).map(HostSettingsText.init)?
            .value(of: "Documentation")
        if let repository = documentation?.firstMatch(of: /^https:\/\/github\.com\/(.+)\/blob\//)?.output.1,
            repository != defaultRepository
        {
            options[.repository] = String(repository)
        }
        return options
    }

    /// The file with these choices, for a host where nothing wrote them down yet.
    var text: String {
        """
        # How this host was set up. Strato's installer and strato-agent keep these
        # choices when they set the host up again. You can change them here.

        """ + Key.allCases.compactMap { key in self[key].map { "\(key.rawValue) = \($0)\n" } }.joined()
    }

    /// What is written down for this host, or else what can be worked out.
    ///
    /// - Returns: nil on a host that the installer didn't set up.
    static func read(from host: HostSetupHost) async throws -> HostSetupOptions? {
        guard let text = host.text(path) else { return await derived(from: host) }
        return try HostSetupOptions(parsing: text)
    }
}

/// Where the installer puts things. The same on every host.
enum HostSetupPaths {
    static let agentConfig = "/etc/strato/config.toml"
    static let state = "/var/lib/strato"
    static let agentUnit = "strato-agent.service"
    static let spireConfig = "/etc/spire/agent.conf"
    static let qemuConfig = "/etc/libvirt/qemu.conf"
    static let sandboxGuest = "/var/lib/strato/sandbox/guest/guest.json"
    static let alloy = "/usr/local/lib/strato/alloy"
    static let alloyConfig = "/etc/strato/alloy/config.alloy"
    static let oldAlloyConfig = "/etc/alloy/config.alloy"
    static let helperConfig = "/etc/spiffe-helper/helper.conf"
    static let needrestart = "/etc/needrestart/conf.d/50-strato.conf"
    static let unattendedUpgrades = "/etc/apt/apt.conf.d/52strato-unattended-upgrades"
    static let packageSource = "/etc/apt/sources.list.d/strato.sources"
    static let packagePreferences = "/etc/apt/preferences.d/strato"
    static let servicePolicy = "/usr/sbin/policy-rc.d"
    /// Where the host's own policy is while Strato's is in place.
    static let ownServicePolicy = "/usr/sbin/policy-rc.d.before-strato"
    static let appArmorAbstraction = "/etc/apparmor.d/abstractions/libvirt-qemu"
    static let localAppArmorAbstraction = "/etc/apparmor.d/local/abstractions/libvirt-qemu"
    static let agentDropIns = "/etc/systemd/system/strato-agent.service.d"
    static let agentName = "/var/lib/strato/agent-name"
    static let alloyData = "/var/lib/strato/alloy"
    static let oldAlloyData = "/var/lib/alloy"
    static let frrDaemons = "/etc/frr/daemons"
    static let spireSocket = "/var/run/spire/sockets/workload.sock"

    static func unit(_ name: String) -> String { "/etc/systemd/system/\(name)" }
}
