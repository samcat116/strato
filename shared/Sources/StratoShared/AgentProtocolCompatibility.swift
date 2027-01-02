import Foundation

/// Compatibility policy for the binary Protobuf workload protocol.
public enum AgentProtocolCompatibility {
    public static let major: UInt32 = 1
    public static let sessionHeader = "Strato-Agent-Session"

    /// Opt in to receiving request trace context at registration.
    public static let requestTraces = "observability/request-traces-v1"

    /// Every feature existing at the hard cutover belongs to major 1. Future
    /// independently deployable behavior adds immutable capability identifiers.
    public static var localOffer: Strato_Agent_V1_ProtocolOffer {
        var offer = Strato_Agent_V1_ProtocolOffer()
        offer.major = major
        offer.capabilities = [
            hostRuntimeDependencies, siteUplinkDependency, nat64, siteUplink, uplinkAddresses, uplinkSwitchMove,
            peeredSite,
            bgpSite, vmGuestIdentity, sandboxStreams, sandboxFiles, cephImageBase, cephLiveClone, volumeRestore,
            volumeSnapshotExport, cephCluster, cephObserver, sandboxDiskSize, companionDependencies, requestTraces,
            objectStorage, serviceBucketRoles, privateObjectStorage, cephObjectGateway, ipv6OnlyNetworks, updatePreview,
        ]
        return offer
    }

    /// The agent may report the host-runtime dependency IDs (`host_storage`,
    /// `qemu_img`, `firecracker`, `sandbox_guest_image`) and the capabilities
    /// they affect (`firecracker_placement`, `sandbox_placement`) on
    /// heartbeats (STR-343). Both enums are closed, so a peer without this
    /// capability would reject a report carrying them.
    public static let hostRuntimeDependencies = "node-dependency/host-runtime-v1"

    /// The agent may report the `site_uplink` dependency on heartbeats (STR-434).
    /// A peer without this capability would reject a report that carries it.
    public static let siteUplinkDependency = "node-dependency/site-uplink-v1"

    /// The agent may report the `coredns` and `alloy` dependencies, and the
    /// `telemetry` role, on heartbeats. A peer without this capability would
    /// reject a report that carries them.
    public static let companionDependencies = "node-dependency/companion-software-v1"

    /// The agent puts a network's `uplink_address` and `uplink_address6` on its
    /// project router (STR-425). An agent without this capability ignores both
    /// fields and keeps the address in its own configuration, so the control
    /// plane must not report the assigned one as the router's.
    public static let uplinkAddresses = "network/uplink-addresses-v1"

    /// The agent moves a network's router to the site's uplink switch when
    /// `uplink_move_attempt` asks for it, and reports `uplink_switch` (STR-439).
    /// An agent without this capability ignores the request.
    public static let uplinkSwitchMove = "network/uplink-switch-move-v1"

    /// The agent understands site translation, DNS64 and the Tayga dependency.
    public static let nat64 = "network/nat64-v1"

    /// The agent takes its uplink from `DesiredStateMessage.site_uplink` (STR-433).
    /// An agent without this capability ignores the field and keeps the uplink in
    /// its own configuration, so the site's settings do not apply on that host.
    public static let siteUplink = "network/site-uplink-v1"

    /// The agent exchanges routes with the other hosts of a peered site and takes
    /// part in their shared address (STR-447). An agent without this capability
    /// sets up its routed uplink there, but no other host learns its addresses.
    public static let peeredSite = "network/peered-site-v1"

    /// The agent announces the site's addresses, and the networks in
    /// `DesiredSiteUplink.announced_networks`, to the upstream routers of a BGP
    /// site (STR-448). An agent without this capability ignores those networks,
    /// and as the network controller it takes their routers' settings off again.
    public static let bgpSite = "network/bgp-site-v1"

    /// The agent routes a network that has no IPv4 subnet, and sets up guests that
    /// have only an IPv6 address. An agent without this capability gives such a
    /// network no router, so its guests get no default route.
    public static let ipv6OnlyNetworks = "network/ipv6-only-v1"

    /// The agent gives a VM with `VMSpec.guest_identity_enabled` a vsock device
    /// and installs the identity daemon in it (STR-172). An agent without this
    /// capability ignores the field and starts the VM without either, so the
    /// control plane must not place such a VM there.
    public static let vmGuestIdentity = "workload/vm-guest-identity-v1"

    /// The agent opens byte streams into sandboxes (`SandboxStreamOpenMessage`)
    /// to a port there (STR-318). An agent without this capability would reject
    /// the message.
    public static let sandboxStreams = "sandbox/streams-v1"

    /// The agent also opens those streams to files in the sandbox (STR-314).
    public static let sandboxFiles = "sandbox/files-v1"

    /// The agent gives a sandbox the root disk size in `SandboxSpec.disk_bytes`.
    /// An agent without this capability ignores the field and starts the
    /// sandbox with a disk as large as its image, so the control plane must not
    /// place a sandbox that asks for a size there.
    public static let sandboxDiskSize = "sandbox/disk-size-v1"

    /// The agent clones a Ceph volume from `DesiredVolumeSource.image_base_volume_id`,
    /// and can delete a volume that has such clones (STR-160). The control plane
    /// must give image bases only to agents with this capability.
    public static let cephImageBase = "storage/ceph-image-base-v1"

    /// The agent clones a Ceph volume while a guest writes it (STR-12). Without
    /// this it waits for the source's VM to stop, so the control plane must not
    /// accept such a clone.
    public static let cephLiveClone = "storage/ceph-live-clone-v1"

    /// The agent applies `DesiredVolumeState.restore` and reports
    /// `restore_generation` (STR-12). An agent without this ignores the field.
    public static let volumeRestore = "storage/volume-restore-v1"

    /// The agent exports volume snapshots to the control plane's object store and
    /// creates volumes from such copies (STR-12).
    public static let volumeSnapshotExport = "storage/volume-snapshot-export-v1"

    /// The agent takes part in the Ceph cluster in `DesiredStateMessage.ceph_cluster`
    /// and reports the `ceph_cluster` dependency (STR-157, STR-158, STR-159). An
    /// agent without this capability ignores the cluster, or a part of what is
    /// asked of it, such as another number of copies, so its host can't be one
    /// of the cluster's.
    public static let cephCluster = "storage/ceph-cluster-v4"

    /// The agent looks at the cluster in `DesiredStateMessage.ceph_observer` and
    /// reports how it is (STR-158).
    public static let cephObserver = "storage/ceph-observer-v1"

    /// The agent manages the S3 gateway in `DesiredStateMessage.object_storage`, with
    /// the projects' accounts, buckets and access keys there, and reports how they are
    /// (#1676, #1678, #1680). An agent without this capability would leave a part of
    /// what is asked of it undone without a word, so it is never chosen.
    public static let objectStorage = "storage/object-storage-v5"

    /// Extends gateway management with an authoritative service role inventory.
    public static let serviceBucketRoles = "storage/service-bucket-roles-v1"

    /// The agent gives guests a private way to the S3 gateway, as asked in
    /// `DesiredStateMessage.private_object_storage` (#1683). Without this
    /// capability its guests go on using the gateway's own address.
    public static let privateObjectStorage = "networking/private-object-storage-v1"

    /// As a cluster's storage controller, the agent runs the S3 gateway in
    /// `DesiredCephController.object_gateway` (#1679). One without this capability
    /// ignores it.
    public static let cephObjectGateway = "storage/ceph-object-gateway-v1"

    /// The agent answers `DesiredStateMessage.previewed_agent_update` (#2136). One
    /// without this capability ignores it, and the control plane doesn't ask.
    public static let updatePreview = "host/update-preview-v1"

    /// Errors intentionally contain no remote values: callers can log them
    /// without leaking arbitrary peer-controlled contents.
    public enum Failure: Error, Equatable, Sendable {
        case missingMajor
        case incompatibleMajor
        case invalidCapability
        case invalidSession
        case unsupportedCapability
        case unofferedCapability
    }

    public static func negotiate(
        local: Strato_Agent_V1_ProtocolOffer,
        remote: Strato_Agent_V1_ProtocolOffer,
        inventorySessionID: UUID
    ) throws -> Strato_Agent_V1_ProtocolAgreement {
        try validate(local)
        try validate(remote)
        guard local.major == remote.major else { throw Failure.incompatibleMajor }
        var result = Strato_Agent_V1_ProtocolAgreement()
        result.major = local.major
        result.capabilities = Array(Set(local.capabilities).intersection(remote.capabilities)).sorted()
        result.inventorySessionID = inventorySessionID.uuidString
        return result
    }

    public static func validate(
        _ agreement: Strato_Agent_V1_ProtocolAgreement,
        offered: Strato_Agent_V1_ProtocolOffer
    ) throws {
        try validate(offered)
        guard agreement.hasMajor else { throw Failure.missingMajor }
        guard agreement.major == offered.major else { throw Failure.incompatibleMajor }
        guard agreement.hasInventorySessionID, UUID(uuidString: agreement.inventorySessionID) != nil else {
            throw Failure.invalidSession
        }
        try validateCapabilities(agreement.capabilities)
        guard Set(agreement.capabilities).isSubset(of: Set(offered.capabilities)) else {
            throw Failure.unofferedCapability
        }
    }

    public static func require(
        _ requirements: Strato_Agent_V1_ProtocolRequirements,
        agreement: Strato_Agent_V1_ProtocolAgreement,
        offered: Strato_Agent_V1_ProtocolOffer
    ) throws {
        try validate(agreement, offered: offered)
        try validateCapabilities(requirements.capabilities)
        guard Set(requirements.capabilities).isSubset(of: Set(agreement.capabilities)) else {
            throw Failure.unsupportedCapability
        }
    }

    private static func validate(_ offer: Strato_Agent_V1_ProtocolOffer) throws {
        guard offer.hasMajor else { throw Failure.missingMajor }
        guard offer.major == major else { throw Failure.incompatibleMajor }
        try validateCapabilities(offer.capabilities)
    }

    /// Lowercase ASCII letters, digits, and `-` `.` `/` `_`.
    private static func isCapabilityByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
            UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "/"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }

    private static func validateCapabilities(_ capabilities: [String]) throws {
        // Bound negotiation work and accept stable ASCII identifiers only.
        guard capabilities.count <= 256 else { throw Failure.invalidCapability }
        for capability in capabilities {
            guard !capability.isEmpty, capability.utf8.count <= 128,
                capability.utf8.allSatisfy(isCapabilityByte)
            else { throw Failure.invalidCapability }
        }
    }
}

extension DesiredObjectStorage {
    /// An older control plane omits service roles even on a session that
    /// negotiated them elsewhere. Omission never authorizes cleanup.
    public func canApply(with capabilities: [String]) -> Bool {
        guard capabilities.contains(AgentProtocolCompatibility.objectStorage) else { return false }
        if managesServiceRoles {
            return capabilities.contains(AgentProtocolCompatibility.serviceBucketRoles)
        }
        return !accounts.values.contains { $0.roles.values.contains(where: \.hasServiceAccountSubjects) }
    }
}
