import Foundation
import StratoShared

/// The software contract carried by the agent, not an observation of this
/// host. Installation metadata and compatibility policy are distinct: being
/// able to observe a dependency does not authorize installing or replacing it.
public enum HostSoftwareCatalog {
    public enum Architecture: String, CaseIterable, Encodable, Sendable {
        case x86_64, arm64

        var go: String { self == .x86_64 ? "amd64" : "arm64" }
        var gnu: String { self == .x86_64 ? "x86_64" : "aarch64" }
    }

    enum InstallWhen: String, Encodable, Sendable {
        case base, ovn, cephCluster, telemetry, sandboxGuest, external
    }

    enum Provisioning: String, Encodable, Sendable {
        case apt, pinnedRelease, agentRelease, external, kernel, operatingSystem
    }

    enum Ownership: String, Encodable, Sendable {
        case sharedHost, strato, externalSite
    }

    struct Package: Encodable, Sendable {
        let name: String
        let architectures: [Architecture]
        /// cephadm alone is installed without recommends (which include Docker).
        let noInstallRecommends: Bool

        init(_ name: String, architectures: [Architecture] = Architecture.allCases, noInstallRecommends: Bool = false) {
            self.name = name
            self.architectures = architectures
            self.noInstallRecommends = noInstallRecommends
        }
    }

    struct Checksum: Encodable, Sendable {
        enum Kind: String, Encodable, Sendable { case releaseSHA256File, releaseSHA256Manifest, pinnedSHA256 }
        let kind: Kind
        /// Name of the upstream checksum asset. A manifest is not a pinned digest.
        let file: String?
        let sha256: String?

        static func file(_ file: String) -> Self { .init(kind: .releaseSHA256File, file: file, sha256: nil) }
        static func manifest(_ file: String) -> Self { .init(kind: .releaseSHA256Manifest, file: file, sha256: nil) }
        static func pinned(_ digest: String) -> Self { .init(kind: .pinnedSHA256, file: nil, sha256: digest) }
    }

    struct Release: Encodable, Sendable {
        struct Asset: Encodable, Sendable {
            let architecture: Architecture
            let name: String
            let checksum: Checksum
        }

        let repository: String
        let version: String
        let tag: String
        let assets: [Asset]

        init(repository: String, version: String, tag: String, asset: (Architecture) -> (String, Checksum)) {
            self.repository = repository
            self.version = version
            self.tag = tag
            assets = Architecture.allCases.map { architecture in
                let (name, checksum) = asset(architecture)
                return Asset(architecture: architecture, name: name, checksum: checksum)
            }
        }
    }

    enum AgentReleaseKind: String, Encodable, Sendable {
        /// Version-tagged releases, published by the v* release workflows.
        case versionTag
        /// Agent-only main-<sha> prereleases, with a distinct archive name.
        case mainPrerelease
    }

    /// A release-relative archive pattern and adjacent verification asset,
    /// tied to the workflow that publishes it. The pattern is not a guarantee
    /// that publication has completed for a particular tag.
    struct AgentReleaseAsset: Encodable, Sendable {
        let name: String
        let releaseKind: AgentReleaseKind
        let architectures: [Architecture]
        let checksum: Checksum

        init(_ name: String, releaseKind: AgentReleaseKind, architectures: [Architecture] = Architecture.allCases) {
            self.name = name
            self.releaseKind = releaseKind
            self.architectures = architectures
            checksum = .file(name + ".sha256")
        }
    }

    struct Setting: Encodable, Sendable {
        let file: String
        let key: String
        let value: String
    }

    struct Entry: Encodable, Sendable {
        let id: String
        let platforms: [String]
        let installWhen: InstallWhen
        let provisioning: Provisioning
        let ownership: Ownership
        let packages: [Package]
        let release: Release?
        /// Release-relative pattern where the operator-selected agent release,
        /// not a separate software pin, determines the artifact.
        let agentReleaseAssets: [AgentReleaseAsset]
        let binaries: [String]
        /// The binaries do the same job, so a host needs only one of them.
        let anyBinarySuffices: Bool
        let services: [String]
        /// Absolute host paths with a known location.
        let configuration: [String]
        /// Agent configuration keys selecting externally supplied paths.
        let configurationKeys: [String]
        let settings: [Setting]
        let functionalCheck: String
        let versionPolicy: DependencyVersionPolicy
        let featureMinimums: [String: SoftwareVersion]
        let notes: String?

        init(
            _ id: String, software: String, platforms: [String] = ["linux"],
            installWhen: InstallWhen, provisioning: Provisioning, ownership: Ownership,
            packages: [Package] = [], release: Release? = nil, agentReleaseAssets: [AgentReleaseAsset] = [],
            binaries: [String] = [], anyBinarySuffices: Bool = false, services: [String] = [],
            configuration: [String] = [],
            configurationKeys: [String] = [], settings: [Setting] = [],
            check: String, minimum: SoftwareVersion? = nil,
            knownProblems: [DependencyVersionPolicy.KnownProblem] = [],
            featureMinimums: [String: SoftwareVersion] = [:], notes: String? = nil
        ) {
            self.id = id
            self.platforms = platforms
            self.installWhen = installWhen
            self.provisioning = provisioning
            self.ownership = ownership
            self.packages = packages
            self.release = release
            self.agentReleaseAssets = agentReleaseAssets
            self.binaries = binaries
            self.anyBinarySuffices = anyBinarySuffices
            self.services = services
            self.configuration = configuration
            self.configurationKeys = configurationKeys
            self.settings = settings
            functionalCheck = check
            versionPolicy = DependencyVersionPolicy(software: software, minimum: minimum, knownProblems: knownProblems)
            self.featureMinimums = featureMinimums
            self.notes = notes
        }
    }

    struct Document: Encodable, Sendable {
        let schemaVersion = 1
        let managedInstallerPlatforms = ["linux"]
        let architectures = Architecture.allCases
        let managedPackageBaseline =
            "Ubuntu 26.04 or later; an alternative distribution may supply compatible dependencies externally"
        let software: [Entry]
    }

    // Canonical version floors. libvirt's RPC version has its own typed
    // representation; preserve both its three-component display and the
    // QEMU-vs-namespaced-RBD distinction.
    public static let minimumLibvirt = LibvirtProbe.Version(major: 11, minor: 5, patch: 0)
    public static let minimumNamespacedRBDLibvirt = LibvirtProbe.Version(major: 11, minor: 6, patch: 0)
    public static let minimumOVN: SoftwareVersion = "26.03"

    private static func version(_ text: String) -> SoftwareVersion {
        guard let value = SoftwareVersion(parsing: text) else {
            preconditionFailure("Invalid catalog version: \(text)")
        }
        return value
    }

    static let libvirt = Entry(
        "libvirt", software: "libvirt", installWhen: .base, provisioning: .apt, ownership: .sharedHost,
        packages: [.init("libvirt-daemon-system"), .init("libvirt-clients")], binaries: ["virsh"],
        services: ["virtqemud.socket", "libvirtd.socket", "virtqemud.service", "libvirtd.service"],
        configuration: ["/etc/libvirt/qemu.conf", "/etc/apparmor.d/local/abstractions/libvirt-qemu"],
        settings: [
            .init(file: "/etc/libvirt/qemu.conf", key: "user", value: "root"),
            .init(file: "/etc/libvirt/qemu.conf", key: "group", value: "root"),
            .init(file: "/etc/libvirt/qemu.conf", key: "dynamic_ownership", value: "1"),
        ],
        check:
            "LibvirtProbe: virsh -c qemu:///system version --daemon; check reachable daemon version, not virsh version",
        minimum: version(minimumLibvirt.description),
        featureMinimums: ["qemuNamespacedRBD": version(minimumNamespacedRBDLibvirt.description)],
        notes:
            "11.5 fixes UEFI snapshot regressions. 11.6 is required only for QEMU attachment of namespaced Ceph RBD. User and group above are managed installer defaults; external configuration may differ."
    )

    static let ovnHost = Entry(
        "ovn-host", software: "OVN", installWhen: .ovn, provisioning: .apt, ownership: .sharedHost,
        packages: [.init("ovn-host"), .init("ovn-common")], binaries: ["ovn-controller", "ovn-appctl"],
        services: ["ovn-host.service", "ovn-controller.service"],
        check:
            "OVNOVSNodeDependencyModule: host component version, active supervisor and functional OVN database connection",
        minimum: minimumOVN)

    static let ovs = Entry(
        "ovs", software: "Open vSwitch", installWhen: .ovn, provisioning: .apt, ownership: .sharedHost,
        packages: [.init("openvswitch-switch"), .init("openvswitch-common")],
        binaries: ["ovs-vswitchd", "ovs-vsctl"],
        services: ["openvswitch-switch.service", "ovs-vswitchd.service"],
        configuration: ["/run/openvswitch/db.sock"],
        check: "OVNOVSNodeDependencyModule: active supervisor, version and reachable OVSDB")

    static let ovnCentral = Entry(
        "ovn-central", software: "The site's central OVN service", installWhen: .external, provisioning: .external,
        ownership: .externalSite, binaries: ["ovn-northd", "ovsdb-server"],
        services: ["ovn-central.service"],
        check: "Read running ovn-northd version via the site's northbound database; report advisory findings",
        knownProblems: [
            .init(since: nil, fixedIn: minimumOVN, message: "Strato needs 26.03 or later"),
            .init(
                since: "26.03", fixedIn: "26.03.3",
                message: "After a security group rule is removed, connections that are already open keep half working. "
                    + "26.03.3 fixes this"),
        ],
        notes: "The host installer provides chassis packages only, not the central databases or northd.")

    static let frr = Entry(
        "frr", software: "FRR", installWhen: .ovn, provisioning: .apt, ownership: .sharedHost,
        packages: [.init("frr"), .init("frr-pythontools")], binaries: ["zebra", "vtysh"], services: ["frr.service"],
        configuration: ["/etc/frr/frr.conf", "/etc/frr/daemons", "/etc/apparmor.d/local/vrrpd"],
        settings: [
            .init(file: "/etc/frr/daemons", key: "bgpd", value: "yes"),
            .init(file: "/etc/frr/daemons", key: "bfdd", value: "yes"),
            .init(file: "/etc/frr/daemons", key: "vrrpd", value: "yes"),
        ],
        check: "FRRDependencyModule: service, expected BGP sessions and VRRP groups for the site's uplink",
        minimum: "10.0",
        notes:
            "10.0 introduces redistribute table-direct. Only BGP or peered sites require FRR. Managed FRR settings apply only to configurations Strato owns."
    )

    static let firecracker = Entry(
        "firecracker", software: "Firecracker", installWhen: .sandboxGuest, provisioning: .pinnedRelease,
        ownership: .strato, release: firecrackerRelease("1.19.0"),
        binaries: ["firecracker", "jailer"],
        configurationKeys: ["firecracker_binary_path", "sandbox_jailer_binary_path"],
        check:
            "FirecrackerDependencyModule and HostPreflight: binary, /dev/kvm, socket directory, kernel pidfd and jailer support",
        minimum: version(FirecrackerSnapshotFeatures.networkOverridesMinimumVersion),
        knownProblems: [
            .init(
                since: "1.16", fixedIn: "1.16.2",
                message: "The host can't reach a sandbox again after it was stopped and started. 1.16.2 fixes this")
        ],
        notes:
            "Each version gets its own folder in /usr/local/lib/strato/firecracker, and earlier ones stay: a snapshot loads only in a version with the same state format. A Firecracker that the host already has is used instead and never replaced. Before a new pin, run the sandbox tests with snapshots from the previous one."
    )

    static let spireAgent = Entry(
        "spire-agent", software: "The SPIRE agent", installWhen: .base, provisioning: .pinnedRelease,
        ownership: .strato, release: spireRelease("1.16.1"), binaries: ["/usr/local/bin/spire-agent"],
        services: ["spire-agent.service"],
        configuration: ["/etc/spire/agent.conf", "/var/lib/spire/agent", "/var/run/spire/sockets/workload.sock"],
        settings: [
            .init(file: "/etc/spire/agent.conf", key: "log_level", value: "WARN"),
            .init(file: "/etc/spire/agent.conf", key: "socket_path", value: "/var/run/spire/sockets/workload.sock"),
        ],
        check:
            "SPIRENodeDependencyModule: usable X.509 SVID (including an external Workload API or files); supervised agent health",
        knownProblems: [
            .init(
                since: nil, fixedIn: "1.15",
                message: "Strato's SPIRE server supports 1.15 and later. "
                    + "Run the agent's installer with --upgrade-spire-agent")
        ],
        notes: "Keep managed SPIRE aligned with the server at 1.16.1. External identity sources remain external.")

    static let alloy = Entry(
        "alloy", software: "Grafana Alloy", installWhen: .telemetry, provisioning: .pinnedRelease,
        ownership: .strato, release: alloyRelease("v1.17.1"), binaries: ["/usr/local/lib/strato/alloy"],
        services: ["strato-alloy.service"], configuration: ["/etc/strato/alloy", "/var/lib/strato/alloy"],
        settings: [
            .init(
                file: "/etc/systemd/system/strato-alloy.service", key: "--server.http.listen-addr",
                value: "127.0.0.1:12346")
        ],
        check: "AlloyDependencyModule: active Strato Alloy unit and spiffe-helper certificate renewal unit",
        notes: "The Strato-owned unit and paths must not replace the operator's Alloy. Telemetry requires systemd.")

    static let spiffeHelper: Entry = {
        let selected = "v0.11.0"
        let release = Release(repository: "https://github.com/spiffe/spiffe-helper", version: selected, tag: selected) {
            architecture in
            // These are the installer-reviewed hashes, not fetched at runtime.
            let digest =
                architecture == .x86_64
                ? "7fba909574320d6a656e2e7d7f0657890fefad08a2abecd86c7bafe62d6d9134"
                : "0386fd6113c4a4fcdd13cbf1663cdc29441d65f25c12a3662c6c9b01505bf329"
            return ("spiffe-helper_\(selected)_Linux-\(architecture.rawValue).tar.gz", .pinned(digest))
        }
        return Entry(
            "spiffe-helper", software: "spiffe-helper", installWhen: .telemetry, provisioning: .pinnedRelease,
            ownership: .strato, release: release, binaries: ["/usr/local/bin/spiffe-helper"],
            services: ["spiffe-helper.service"], configuration: ["/etc/spiffe-helper"],
            check: "AlloyDependencyModule: active spiffe-helper supervisor (certificate renewal unit)",
            notes:
                "The current installer has legacy shared-looking paths; ownership must be established before modifying them."
        )
    }()

    static let tayga: Entry = {
        let version = "0.9.7"
        let release = Release(repository: "https://github.com/apalrd/tayga", version: version, tag: version) {
            let digest =
                $0 == .arm64
                ? "f613c3b61ba663da8d0865da6085b295a4d981e6ee3126a6fa6b73430938ca14"
                : "9508582a58b4682e7294aec2cfa1e2640fe8438fe9462ad19dcc9d76799d0165"
            return ("tayga-\(version)-linux-\($0.go)", .pinned(digest))
        }
        return Entry(
            "tayga", software: "Tayga", installWhen: .ovn, provisioning: .pinnedRelease, ownership: .strato,
            release: release, binaries: ["/usr/local/bin/tayga"], services: ["strato-tayga.service"],
            configuration: ["/var/lib/strato/nat64"],
            check: "TaygaDependencyModule: translation through the host TUN device",
            notes: "Only needed on gateway hosts at sites with managed NAT64.")
    }()

    static let coredns: Entry = {
        let selected = "1.12.0"
        let release = Release(repository: "https://github.com/coredns/coredns", version: selected, tag: "v\(selected)")
        {
            architecture in
            let asset = "coredns_\(selected)_linux_\(architecture.go).tgz"
            return (asset, checksum(of: "v\(selected)/\(asset)", else: .file("\(asset).sha256")))
        }
        return Entry(
            "coredns", software: "CoreDNS", installWhen: .ovn, provisioning: .pinnedRelease, ownership: .strato,
            release: release, binaries: ["/usr/local/bin/coredns"], configuration: ["/var/lib/strato/resolver"],
            check: "CoreDNSDependencyModule: resolver binary, rendered configuration and serving/restart state",
            notes:
                "Agent-supervised process, not a systemd unit. Zone reload behavior is verified for this pin in CoreDNSZoneRenderer."
        )
    }()

    /// What was in the releases when they were chosen (downloaded and hashed
    /// 2026-12-30, Firecracker 2027-01-01). A checksum from beside a download says nothing once somebody
    /// has replaced both, so Strato installs only these by itself. A new version
    /// needs new ones.
    private static let reviewedDigests = [
        "v1.12.0/coredns_1.12.0_linux_amd64.tgz":
            "c835bd5e9ba9a98df9631e5a3f0effc60f03ccb9c687c91ae2c85ebf7ab1fc34",
        "v1.12.0/coredns_1.12.0_linux_arm64.tgz":
            "4946f3110fee46e53acfaef51ebc1a5a844b50411974fd652fa6935128f56271",
        "v1.19.0/firecracker-v1.19.0-x86_64.tgz":
            "400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a",
        "v1.19.0/firecracker-v1.19.0-aarch64.tgz":
            "73ff6d342a3a318c8c233325dbcbc422ee40713ea174d53c190bf76cd2f6d19d",
        "v1.16.1/spire-1.16.1-linux-amd64-musl.tar.gz":
            "ee687fa253b43deab0c559390478a3973003ddbf95332eb2a32865ad83263bbd",
        "v1.16.1/spire-1.16.1-linux-arm64-musl.tar.gz":
            "b0510ece8986e0100b36939733d09a5af0e18cabd13348f7dfa3d39b1970b92b",
        "v1.17.1/alloy-linux-amd64.zip":
            "b92bfa2815a0a2c51477b4965d1ace3bf2ffc7b841e1361bd4cda6069e8c65bd",
        "v1.17.1/alloy-linux-arm64.zip":
            "730d41d959c2e759d088c8b3d2dab6e8fa37b39ab04dd6a6a9ddbcc3eddb5836",
    ]

    private static func checksum(of asset: String, else published: Checksum) -> Checksum {
        reviewedDigests[asset].map(Checksum.pinned) ?? published
    }

    private static func spireRelease(_ version: String) -> Release {
        Release(repository: "https://github.com/spiffe/spire", version: version, tag: "v\(version)") {
            let asset = "spire-\(version)-linux-\($0.go)-musl"
            return (
                "\(asset).tar.gz",
                checksum(of: "v\(version)/\(asset).tar.gz", else: .manifest("\(asset)_sha256sum.txt"))
            )
        }
    }

    private static func firecrackerRelease(_ version: String) -> Release {
        Release(
            repository: "https://github.com/firecracker-microvm/firecracker", version: version, tag: "v\(version)"
        ) {
            let asset = "firecracker-v\(version)-\($0.gnu).tgz"
            return (asset, checksum(of: "v\(version)/\(asset)", else: .file("\(asset).sha256.txt")))
        }
    }

    private static func alloyRelease(_ version: String) -> Release {
        Release(repository: "https://github.com/grafana/alloy", version: version, tag: version) {
            let asset = "alloy-linux-\($0.go).zip"
            return (asset, checksum(of: "\(version)/\(asset)", else: .manifest("SHA256SUMS")))
        }
    }

    /// Where to get `version` of a program that Strato installs. Nil when there
    /// is nothing to check a download of that version with.
    static func release(of entry: Entry, version: String) -> Release? {
        if version == entry.release?.version { return entry.release }
        return switch entry.id {
        case spireAgent.id: spireRelease(version)
        case alloy.id: alloyRelease(version)
        // spiffe-helper publishes no checksums, so only the list's version has them.
        default: nil
        }
    }

    static let document = Document(software: [
        .init(
            "strato-agent", software: "Strato agent", installWhen: .base, provisioning: .agentRelease,
            ownership: .strato,
            agentReleaseAssets: [
                .init("strato-linux-{arch}.tar.gz", releaseKind: .versionTag),
                .init("strato-agent-linux-{arch}.tar.gz", releaseKind: .mainPrerelease),
            ],
            binaries: ["/usr/local/bin/strato-agent"], services: ["strato-agent.service"],
            configuration: ["/etc/strato/config.toml", "/var/lib/strato", "/etc/systemd/system/strato-agent.service"],
            settings: [
                .init(file: "/etc/systemd/system/strato-agent.service", key: "KillMode", value: "process"),
                .init(file: "/etc/systemd/system/strato-agent.service", key: "Restart", value: "on-failure"),
            ],
            check: "Release checksum, executable --version, enrollment and healthy authenticated registration",
            notes:
                "Version comes from selected release; each archive requires its adjacent .sha256. Main prereleases use strato-agent-linux-*."
        ),
        .init(
            "qemu", software: "QEMU / disk and firmware tooling", installWhen: .base, provisioning: .apt,
            ownership: .sharedHost,
            packages: [
                .init("qemu-utils"), .init("qemu-system-x86", architectures: [.x86_64]),
                .init("ovmf", architectures: [.x86_64]), .init("qemu-system-arm", architectures: [.arm64]),
                .init("qemu-efi-aarch64", architectures: [.arm64]), .init("libglib2.0-0"),
            ],
            binaries: ["qemu-img"], configuration: ["/usr/share/qemu/firmware"],
            check:
                "HostPreflight / QemuImgDependencyModule: executable qemu-img, libvirt QEMU availability and firmware descriptors"
        ),
        libvirt,
        .init(
            "swtpm", software: "Software TPM", installWhen: .base, provisioning: .apt, ownership: .sharedHost,
            packages: [.init("swtpm"), .init("swtpm-tools")], binaries: ["swtpm"],
            check: "HostPreflight: executable swtpm; libvirt supervises the per-guest TPM"),
        .init(
            "seed-iso", software: "Cloud-init seed ISO", installWhen: .base, provisioning: .apt, ownership: .sharedHost,
            packages: [.init("genisoimage")], binaries: ["genisoimage", "mkisofs"], anyBinarySuffices: true,
            check: "Installer preflight: an executable ISO generator for cloud-init"),
        .init(
            "ceph-client", software: "Ceph client", installWhen: .base, provisioning: .apt, ownership: .sharedHost,
            packages: [.init("ceph-common")], binaries: ["rbd"],
            check:
                "CephClientNodeDependencyModule: rbd executable; QEMU namespaced RBD feature floor; scoped operations prove pool access",
            notes: "ceph.conf and keyring locations depend on the configured backend."
        ),
        .init(
            "ceph-cluster", software: "Managed Ceph host tooling", installWhen: .cephCluster, provisioning: .apt,
            ownership: .sharedHost,
            packages: [
                .init("cephadm", noInstallRecommends: true), .init("podman"), .init("lvm2"), .init("chrony"),
                .init("openssh-server"),
            ], binaries: ["cephadm", "podman"], services: ["chrony.service", "ssh.service"],
            check: "CephHostPrerequisites and cluster health: cephadm, container runtime, LVM, clocks and SSH"),
        .init(
            "host-tools", software: "Host support tools", installWhen: .base, provisioning: .apt,
            ownership: .sharedHost,
            packages: [.init("socat"), .init("ca-certificates")], binaries: ["socat"],
            check: "Installer package presence; no independent ongoing module"),
        ovnHost,
        ovs,
        ovnCentral, frr,
        .init(
            "network-tools", software: "Resolver and routed uplink tools", installWhen: .ovn, provisioning: .apt,
            ownership: .sharedHost, packages: [.init("procps"), .init("nftables"), .init("iputils-ping")],
            binaries: ["ip", "tc", "sysctl", "nft"],
            check: "HostPreflight: ip, tc, OVN/OVS tools and reverse-path filtering; resolver/uplink functional probes",
            notes:
                "ip and tc come from iproute2, already expected by the installer; no explicit iproute2 package in its list today."
        ),
        spireAgent, coredns, tayga, alloy, spiffeHelper,
        .init(
            "telemetry-tools", software: "Telemetry archive tools", installWhen: .telemetry, provisioning: .apt,
            ownership: .sharedHost, packages: [.init("unzip")], binaries: ["unzip"],
            check: "Installer can extract Alloy archive"),
        firecracker,
        .init(
            "sandbox-guest", software: "Sandbox guest kernel and image", installWhen: .sandboxGuest,
            provisioning: .agentRelease, ownership: .strato,
            agentReleaseAssets: [
                .init("sandbox-guest-x86_64.tar.gz", releaseKind: .versionTag, architectures: [.x86_64]),
                .init("sandbox-guest-aarch64.tar.gz", releaseKind: .versionTag, architectures: [.arm64]),
            ],
            configuration: ["/var/lib/strato/sandbox/guest"],
            check:
                "SandboxGuestImageDependencyModule: guest image directory presence; runtime validates required artifacts",
            notes:
                "Guest assets are published only for version-tagged releases, not main prereleases. Requires Firecracker and KVM."
        ),
        .init(
            "linux-kernel", software: "Linux virtualization kernel interfaces", installWhen: .external,
            provisioning: .kernel, ownership: .sharedHost,
            check:
                "HostPreflight and HypervisorProbe: /dev/kvm access for acceleration/Firecracker; kernel pidfd and vhost-vsock support where needed",
            featureMinimums: ["firecrackerPIDFD": "5.3"],
            notes:
                "QEMU can use slow emulation without KVM. Firecracker requires KVM; do not infer capability from a kernel version alone."
        ),
        .init(
            "apple-virtualization", software: "Apple Virtualization.framework", platforms: ["macos"],
            installWhen: .external, provisioning: .operatingSystem, ownership: .sharedHost,
            check: "Agent runtime entitlement and native virtualization availability probe",
            notes:
                "No managed Linux installer on macOS. Native agent operation needs an external identity source; this catalog is not proof of capability."
        ),
    ])

    /// Stable, versioned JSON. The caller need not read configuration, have
    /// root, run systemd or connect to the control plane to obtain it.
    public static func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(document), as: UTF8.self)
    }
}
