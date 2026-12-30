import Foundation
import SwiftProtobuf

// MARK: - Desired VM State

/// The state the control plane wants a VM to be in. Distinct from `VMStatus`,
/// which is purely *observed*: desired state is a goal ("be running"), never a
/// report ("is starting"), so it has no transitional or diagnostic cases.
///
/// Decoding is deliberately strict (no tolerant fallback like `VMStatus`):
/// misinterpreting a desired status could stop or delete a running VM, so an
/// unknown value fails the whole sync and the agent keeps its current state.
/// Adding an instruction requires a negotiated capability before it is sent.
public typealias DesiredVMStatus = Strato_Agent_V1_DesiredVMStatus
extension Strato_Agent_V1_DesiredVMStatus: Codable {

    /// Whether an observed status already satisfies this goal, i.e. the
    /// reconciler has nothing to do. `.created` satisfies `.shutdown` because
    /// a defined-but-never-booted VM and a shut-down VM are the same resting
    /// state ("exists, not running") — they differ only in history.
    public func isSatisfied(by observed: VMStatus) -> Bool {
        switch self {
        case .running:
            return observed == .running
        case .paused:
            return observed == .paused
        case .shutdown:
            return observed == .shutdown || observed == .created
        case .absent:
            return false  // absence is confirmed by omission from the observed set, never by a status
        case .unspecified, .UNRECOGNIZED:
            return false
        }
    }

    public var protocolValue: String {
        switch self {
        case .running: return "Running"
        case .shutdown: return "Shutdown"
        case .paused: return "Paused"
        case .absent: return "Absent"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "Running": self = .running
        case "Shutdown": self = .shutdown
        case "Paused": self = .paused
        case "Absent": self = .absent
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.running, .shutdown, .paused, .absent] }

    public init(from decoder: any Swift.Decoder) throws {
        self = try LegacyJSONEnum.decode(from: decoder, using: Self.init(rawValue:))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try LegacyJSONEnum.encode(self, as: protocolValue, to: encoder)
    }
}

// MARK: - Edge nonces

/// The restore the control plane wants a workload to have performed, carried on
/// its desired entry as a monotonic nonce (ADR 0001 stage 9, STR-151).
///
/// A restore is an *edge*, not a state: "the VM should be at checkpoint C" is
/// not something an agent can re-converge on, because the guest starts writing
/// the moment it resumes. The `kubectl rollout restart` answer to that shape is
/// to put **how many times it was asked** in the desired state — the edge
/// becomes a state the moment it is counted. The agent keeps a durable record of
/// the last nonce it applied per workload and acts only when this one outranks
/// it, so a replayed or re-driven sync cannot rewind a live guest a second time.
///
/// Absent means "no restore has ever been asked for", never "undo one".
public typealias DesiredRestore = Strato_Agent_V1_DesiredRestore
extension Strato_Agent_V1_DesiredRestore {

    public init(
        generation: Int64,
        snapshotId: UUID,
        artifacts: [SandboxSnapshotArtifactDescriptor]? = nil
    ) {
        self.init()
        self._jsonGeneration = generation
        self._jsonSnapshotId = snapshotId
        self._jsonArtifacts = artifacts
    }

}

/// Which X.509 identity an agent is to obtain for one guest, and the placement
/// it may ask under (STR-167).
public typealias GuestCertificateAssignment = Strato_Agent_V1_GuestCertificateAssignment
extension Strato_Agent_V1_GuestCertificateAssignment {

    public init(spiffeId: String, placementGeneration: Int64) {
        self.init()
        self.spiffeID = spiffeId
        self.placementGeneration = placementGeneration
    }

}

/// One VM's authoritative desired state, as assembled by the control plane.
public typealias DesiredVMState = Strato_Agent_V1_DesiredVMState
extension Strato_Agent_V1_DesiredVMState {

    public init(
        vmId: UUID,
        hypervisorType: HypervisorType,
        spec: VMSpec,
        desiredStatus: DesiredVMStatus,
        generation: Int64,
        imageInfo: ImageInfo? = nil,
        metadata: InstanceMetadata? = nil,
        rebootGeneration: Int64? = nil,
        restore: DesiredRestore? = nil,
        guestConfig: GuestConfig? = nil,
        guestConfigFailedGeneration: Int64? = nil,
        guestCertificate: GuestCertificateAssignment? = nil
    ) {
        self.init()
        self._jsonVmId = vmId
        self._jsonHypervisorType = hypervisorType
        self._jsonSpec = spec
        self._jsonDesiredStatus = desiredStatus
        self._jsonGeneration = generation
        self._jsonImageInfo = imageInfo
        self._jsonMetadata = metadata
        self._jsonRebootGeneration = rebootGeneration
        self._jsonRestore = restore
        self._jsonGuestConfig = guestConfig
        self._jsonGuestConfigFailedGeneration = guestConfigFailedGeneration
        self._jsonGuestCertificate = guestCertificate
    }

}

// MARK: - Desired Sandbox State

/// One sandbox's authoritative desired state, as assembled by the control
/// plane. Mirrors `DesiredVMState` semantics exactly: level-triggered,
/// generation-guarded, safe to drop or replay.
public typealias DesiredSandboxState = Strato_Agent_V1_DesiredSandboxState
extension Strato_Agent_V1_DesiredSandboxState {

    public init(
        sandboxId: UUID,
        spec: SandboxSpec,
        desiredStatus: DesiredSandboxStatus,
        generation: Int64,
        registryCredential: RegistryCredential? = nil,
        restore: DesiredRestore? = nil,
        suspensionStorageBudgetBytes: Int64? = nil,
        suspensionAfterSnapshotId: UUID? = nil,
        suspensionCheckpointId: UUID? = nil,
        automaticSuspensionFence: SandboxAutomaticSuspensionFence? = nil,
        idleControlPlaneRevision: Int64? = nil,
        idlePendingCommandCount: Int? = nil,
        guestCertificate: GuestCertificateAssignment? = nil
    ) {
        self.init()
        self._jsonSandboxId = sandboxId
        self._jsonSpec = spec
        self._jsonDesiredStatus = desiredStatus
        self._jsonGeneration = generation
        self._jsonRegistryCredential = registryCredential
        self._jsonRestore = restore
        self._jsonSuspensionStorageBudgetBytes = suspensionStorageBudgetBytes
        self._jsonSuspensionAfterSnapshotId = suspensionAfterSnapshotId
        self._jsonSuspensionCheckpointId = suspensionCheckpointId
        self._jsonAutomaticSuspensionFence = automaticSuspensionFence
        self._jsonIdleControlPlaneRevision = idleControlPlaneRevision
        self._jsonIdlePendingCommandCount = idlePendingCommandCount
        self._jsonGuestCertificate = guestCertificate
    }

}

// MARK: - Desired Volume State

/// The state the control plane wants a volume's *data* to be in.
///
/// Two cases, deliberately: a volume has no run state, so attachment is a
/// *field* of the entry rather than a status. Modelling attach as a status
/// would make "present, but the attach failed" unrepresentable, and it would
/// collide with size, which moves independently of where the volume is
/// plugged in.
///
/// Decoded strictly, like `DesiredVMStatus` and for a sharper version of the
/// same reason: misreading a desired volume status destroys the only copy of
/// user data. An unknown value fails the whole sync and the agent keeps what
/// it has.
public typealias DesiredVolumeStatus = Strato_Agent_V1_DesiredVolumeStatus
extension Strato_Agent_V1_DesiredVolumeStatus: Codable {

    public var protocolValue: String {
        switch self {
        case .present: return "Present"
        case .absent: return "Absent"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "Present": self = .present
        case "Absent": self = .absent
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.present, .absent] }

    public init(from decoder: any Swift.Decoder) throws {
        self = try LegacyJSONEnum.decode(from: decoder, using: Self.init(rawValue:))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try LegacyJSONEnum.encode(self, as: protocolValue, to: encoder)
    }
}

/// How a volume that does not yet exist on this host gets its initial bytes: a
/// create *strategy*, not an operation — the `SandboxSpec.restoreFrom`
/// pattern (issue #427) applied to what used to be `volume_clone`.
///
/// Consulted only when the volume is absent from the host. A volume that
/// already exists ignores this field forever, which is what makes a replayed
/// or re-driven sync unable to re-clone over live data.
///
/// A `String` discriminator rather than a Swift enum with associated values:
/// an unrecognized `kind` must fail *this volume* — surfacing as its
/// `lastError` — never the whole `DesiredStateMessage`.
public typealias DesiredVolumeSource = Strato_Agent_V1_DesiredVolumeSource
extension Strato_Agent_V1_DesiredVolumeSource {
    /// Allocate an empty disk of `DesiredVolumeState.sizeBytes`.
    public static let blank = "blank"
    /// Materialize from an image artifact; `imageInfo` carries the locator.
    public static let image = "image"
    /// Copy another volume on this same agent; `sourceVolumeId` names it.
    public static let clone = "clone"

    public init(
        kind: String,
        imageInfo: ImageInfo? = nil,
        artifactKind: ArtifactKind? = nil,
        sourceVolumeId: UUID? = nil,
        sourceVMId: UUID? = nil,
        sourceFormat: String? = nil
    ) {
        self.init()
        self._jsonKind = kind
        self._jsonImageInfo = imageInfo
        self._jsonArtifactKind = artifactKind
        self._jsonSourceVolumeId = sourceVolumeId
        self._jsonSourceVMId = sourceVMId
        self._jsonSourceFormat = sourceFormat
    }

    /// `imageBaseVolumeId` names the Ceph volume that holds these bytes, once `imageBaseReady`.
    public static func image(
        _ info: ImageInfo, artifactKind: ArtifactKind, imageBaseVolumeId: UUID? = nil,
        imageBaseReady: Bool? = nil
    ) -> DesiredVolumeSource {
        var source = DesiredVolumeSource(kind: Self.image, imageInfo: info, artifactKind: artifactKind)
        source.optionalImageBaseVolumeID = imageBaseVolumeId?.uuidString
        source.optionalImageBaseReady = imageBaseReady
        return source
    }

    public static func clone(
        from volumeId: UUID, sourceVMId: UUID? = nil, format: String? = nil
    ) -> DesiredVolumeSource {
        DesiredVolumeSource(
            kind: Self.clone, sourceVolumeId: volumeId, sourceVMId: sourceVMId,
            sourceFormat: format)
    }

    /// The exported copy of a snapshot, or, with nil, one that is gone.
    public static func clone(fromExport exportId: UUID?) -> DesiredVolumeSource {
        var source = DesiredVolumeSource(kind: Self.clone)
        source.optionalSnapshotExportID = exportId?.uuidString
        return source
    }
}

/// Absolute per-volume I/O ceilings (STR-19).
///
/// Total-only, deliberately. QEMU and libvirt can both express read/write
/// splits, burst allowances and bucket sizes; none of them has a caller here
/// yet, and one knob per dimension is the version that can be explained in a
/// UI. Optional members can be added later without a version bump.
///
/// **The all-nil value and `nil` are two spellings of one fact, and the two
/// sides of the wire resolve that ambiguity in opposite directions.** Get this
/// backwards and the bug is invisible until a mixed-version fleet:
///
/// - On a **desired** entry, always normalize: an all-nil value must travel as
///   an absent field, or an agent comparing present-but-empty against nil
///   re-plans a throttle that is already applied, forever. `normalized(_:_:)`
///   is the single door every desired producer goes through.
/// - On an **observed** entry, never normalize. Nil there means *"this agent
///   does not report applied limits"*; a present-but-empty value means
///   *"applied, and the answer is uncapped"*. Collapse the two and an agent
///   that has never heard of ceilings has its silence read as a deliberate
///   clear — which, with no capability gate on this feature, is the one
///   misreading that matters.
public typealias VolumeIOLimits = Strato_Agent_V1_VolumeIOLimits
extension Strato_Agent_V1_VolumeIOLimits: Codable {

    /// Whether this carries no cap at all. Equal *in effect* to nil, but not
    /// `==` to it, which is exactly why `normalized(_:_:)` exists.
    public var isEmpty: Bool { _jsonIopsTotal == nil && _jsonBpsTotal == nil }

    public init(iopsTotal: Int64? = nil, bpsTotal: Int64? = nil) {
        self.init()
        self._jsonIopsTotal = iopsTotal
        self._jsonBpsTotal = bpsTotal
    }

    /// Nil for an all-nil pair, so "uncapped" has exactly one spelling on the
    /// desired side. Every desired producer builds through this rather than
    /// calling the initializer directly.
    public static func normalized(iopsTotal: Int64?, bpsTotal: Int64?) -> VolumeIOLimits? {
        guard iopsTotal != nil || bpsTotal != nil else { return nil }
        return VolumeIOLimits(iopsTotal: iopsTotal, bpsTotal: bpsTotal)
    }

    private enum CodingKeys: String, CodingKey { case iopsTotal; case bpsTotal }

    public init(from decoder: any Swift.Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self._jsonIopsTotal = try container.decodeIfPresent(Int64.self, forKey: .iopsTotal)
        self._jsonBpsTotal = try container.decodeIfPresent(Int64.self, forKey: .bpsTotal)
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(_jsonIopsTotal, forKey: .iopsTotal)
        try container.encodeIfPresent(_jsonBpsTotal, forKey: .bpsTotal)
    }

}

/// The measured aggregate I/O rate for one attached volume (STR-270).
///
/// This is deliberately a rate rather than raw libvirt counters. A QEMU
/// process resets those counters on every restart, while operators need a
/// directly comparable value beside the configured and applied ceilings.
/// Nil on `ObservedVolumeState` means no two live samples were available yet
/// (including a stopped or newly adopted domain), never zero activity.
public typealias VolumeIOObservedRate = Strato_Agent_V1_VolumeIOObservedRate
extension Strato_Agent_V1_VolumeIOObservedRate {

    public init(iops: Double, bytesPerSecond: Double) {
        self.init()
        self._jsonIops = iops
        self._jsonBytesPerSecond = bytesPerSecond
    }

}

/// Where a volume should be plugged in. Nil on the desired entry means
/// "detached"; a value means the agent should have this volume presented to
/// `vmId` as `deviceName`.
public typealias DesiredVolumeAttachment = Strato_Agent_V1_DesiredVolumeAttachment
extension Strato_Agent_V1_DesiredVolumeAttachment {

    public init(vmId: UUID, deviceName: VolumeDeviceName, readonly: Bool = false, bootOrder: Int? = nil) {
        self.init()
        self._jsonVmId = vmId
        self._jsonDeviceName = deviceName
        self._jsonReadonly = readonly
        self._jsonBootOrder = bootOrder
    }

}

/// One volume's authoritative desired state (ADR 0001 stage 5, STR-148).
/// Mirrors `DesiredVMState` semantics exactly: level-triggered,
/// generation-guarded, safe to drop or replay.
///
/// There is no `poolId`: an agent consumes the typed `storage` configuration,
/// not the control-plane pool row that produced it. There is no `storagePath`,
/// because the selected backend owns realization; its attachment travels the
/// other way on the observed report.
public typealias DesiredVolumeState = Strato_Agent_V1_DesiredVolumeState
extension Strato_Agent_V1_DesiredVolumeState {

    public init(
        volumeId: UUID,
        desiredStatus: DesiredVolumeStatus,
        generation: Int64,
        sizeBytes: Int64,
        format: String,
        storage: DesiredVolumeStorage = .local,
        source: DesiredVolumeSource? = nil,
        attachment: DesiredVolumeAttachment? = nil,
        ioLimits: VolumeIOLimits? = nil,
        blockMode: VolumeBlockMode = .conservative,
        restore: DesiredRestore? = nil
    ) {
        self.init()
        self._jsonVolumeId = volumeId
        self._jsonDesiredStatus = desiredStatus
        self._jsonGeneration = generation
        self._jsonSizeBytes = sizeBytes
        self._jsonFormat = format
        self._jsonStorage = storage
        self._jsonSource = source
        self._jsonAttachment = attachment
        self._jsonIoLimits = ioLimits
        self._jsonBlockMode = blockMode
        self.optionalRestore = restore
    }

}

// MARK: - Request traces

/// The trace of the request that gave a workload its current generation
/// (STR-463), which the agent's work on that generation joins.
public typealias WorkloadRequestTrace = Strato_Agent_V1_WorkloadRequestTrace
extension Strato_Agent_V1_WorkloadRequestTrace {

    /// - Parameter traceparent: The request's W3C Trace Context `traceparent`.
    public init(kind: WorkloadKind, workloadId: UUID, generation: Int64, traceparent: String) {
        self.init()
        self.kind = kind
        self.workloadID = workloadId.uuidString
        self.generation = generation
        self.traceparent = traceparent
    }
}

// MARK: - Workload tombstones

/// The control plane's explicit instruction to remove a workload an agent
/// holds but no database row describes (STR-98).
///
/// Absence from a sync is deliberately *not* this. The agent holds anything it
/// has that a sync omits and reports it back as an `UnrecognizedWorkload`; only
/// after the control plane confirms no row exists does a tombstone authorize
/// the teardown. That collapses the destructive path into the one that already
/// exists — a `.absent` desired entry — and makes every teardown traceable to a
/// control-plane decision rather than to a silence.
///
/// `generation` outranks whatever the agent last applied for the workload, so
/// the reconciler's staleness guard admits it exactly like any other desired
/// entry.
public typealias DesiredWorkloadTombstone = Strato_Agent_V1_DesiredWorkloadTombstone
extension Strato_Agent_V1_DesiredWorkloadTombstone {

    public init(kind: WorkloadKind, workloadId: UUID, generation: Int64) {
        self.init()
        self._jsonKind = kind
        self._jsonWorkloadId = workloadId
        self._jsonGeneration = generation
    }

}

// MARK: - Desired Agent Update

/// The agent build the control plane wants this agent to be running, carried
/// on the desired-state sync (issue #434). Since v28 this is the *only* way an
/// agent is updated: the imperative `agent_update` message is gone and the
/// operator's "update now" assigns this field too (ADR 0001 stage 6). Artifact
/// URL and checksum are resolved fresh at sync assembly, so a long-desired
/// update never carries a stale link.
///
/// Level-triggered and idempotent: an agent already running `targetVersion`
/// diffs this to nothing, and absence of the field means "no opinion" — never
/// "downgrade". The agent converges through download/verify/swap/restart, but
/// only when its local preconditions hold (not containerized, no in-flight
/// reconcile work); otherwise it reports why via
/// `ObservedStateReport.agentUpdateStatus` and retries on later syncs.
public typealias DesiredAgentUpdate = Strato_Agent_V1_DesiredAgentUpdate
extension Strato_Agent_V1_DesiredAgentUpdate {

    public init(
        targetVersion: String,
        artifactURL: String,
        sha256: String,
        artifactKind: AgentUpdateArtifactKind,
        tarballMember: String? = nil,
        assignedAtMs: Int64? = nil
    ) {
        self.init()
        self._jsonTargetVersion = targetVersion
        self._jsonArtifactURL = artifactURL
        self._jsonSha256 = sha256
        self._jsonArtifactKind = artifactKind
        self._jsonTarballMember = tarballMember
        self._jsonAssignedAtMs = assignedAtMs
    }

    /// `artifactURL` with query and userinfo stripped, safe for logs.
    public var redactedArtifactURL: String {
        Self.redactURL(_jsonArtifactURL)
    }

    /// Artifact URLs may carry credentials — presigned query tokens or
    /// userinfo are often the only way to authenticate a private mirror
    /// download. Log this form, never the raw value, on both sides of the
    /// wire.
    public static func redactURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else { return "<unparseable-url>" }
        let hadQuery = components.query != nil
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        guard let base = components.string else { return "<unparseable-url>" }
        return hadQuery ? base + "?[redacted]" : base
    }

}

public typealias AgentUpdateVerdict = Strato_Agent_V1_AgentUpdateVerdict

/// Whether an agent that was just updated may stay.
public typealias AgentUpdateReview = Strato_Agent_V1_AgentUpdateReview
extension Strato_Agent_V1_AgentUpdateReview {
    public init(verdict: AgentUpdateVerdict, reason: String? = nil) {
        self.init()
        self.verdict = verdict
        self.optionalReason = reason
    }
}

/// A permanent instruction to remove one retired Ceph runtime credential from
/// an agent. It is append-only and intentionally has no generation or expiry:
/// current, re-enrolled, and future clients in the cluster's site all receive
/// the same tombstone, making cleanup idempotent across outages and reinstalls.
public typealias DesiredCephCredentialRevocation = Strato_Agent_V1_DesiredCephCredentialRevocation
extension Strato_Agent_V1_DesiredCephCredentialRevocation {

    public init(clusterId: UUID, credentialId: UUID) {
        self.init()
        self._jsonClusterId = clusterId
        self._jsonCredentialId = credentialId
    }

}

/// Control plane → agent: the full authoritative set of VMs that should exist
/// on the receiving agent.
///
/// Full-list semantics make the message level-triggered and idempotent:
/// identical syncs diff to nothing, and the message is safe to drop, replay, or
/// reorder (per-VM `generation` guards handle reordering). Fetched on agent
/// registration, nudged on any desired-state change, and fetched
/// unconditionally on an agent-owned interval as the correctness backstop.
///
/// Omission is **not** teardown (STR-98). A workload the agent holds that this
/// message does not list is held, untouched, and reported back as an
/// `UnrecognizedWorkload`; it is removed only once the control plane answers
/// with a `DesiredWorkloadTombstone` (or an ordinary `.absent` entry). Before
/// that, the whole safety of a host's workloads rested on the assembler's
/// `WHERE` clause returning a complete list.
public typealias DesiredStateMessage = Strato_Agent_V1_DesiredStateMessage
extension Strato_Agent_V1_DesiredStateMessage: WebSocketMessage {
    public var type: MessageType { .desiredState }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        syncId: String = UUID().uuidString,
        vms: [DesiredVMState],
        sandboxes: [DesiredSandboxState] = [],
        networks: [DesiredNetworkState] = [],
        networksAuthoritative: Bool = true,
        networkControllerEpoch: UInt64? = nil,
        networkSiteId: UUID? = nil,
        vacatedNetworkSiteId: UUID? = nil,
        desiredAgentUpdate: DesiredAgentUpdate? = nil,
        securityGroups: [DesiredSecurityGroup]? = nil,
        tombstones: [DesiredWorkloadTombstone] = [],
        volumes: [DesiredVolumeState] = [],
        snapshots: [DesiredSnapshotState] = [],
        cephCredentialRevocations: [DesiredCephCredentialRevocation] = [],
        dnsZones: [DesiredDNSZone]? = nil,
        siteUplink: DesiredSiteUplink? = nil,
        cephCluster: DesiredCephCluster? = nil,
        cephObserver: DesiredCephObserver? = nil,
        objectStorage: DesiredObjectStorage? = nil,
        privateObjectStorage: DesiredPrivateObjectStorage? = nil,
        agentUpdateReview: AgentUpdateReview? = nil,
        hostSetupPermission: HostSetupPermission? = nil,
        previewedAgentUpdate: DesiredAgentUpdate? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSyncId = syncId
        self._jsonVms = vms
        self._jsonSandboxes = sandboxes
        self._jsonNetworks = networks
        self._jsonNetworksAuthoritative = networksAuthoritative
        self._jsonNetworkControllerEpoch = networkControllerEpoch
        self.optionalNetworkSiteID = networkSiteId?.uuidString
        self.optionalVacatedNetworkSiteID = vacatedNetworkSiteId?.uuidString
        self._jsonDesiredAgentUpdate = desiredAgentUpdate
        self._jsonSecurityGroups = securityGroups
        self._jsonTombstones = tombstones
        self._jsonVolumes = volumes
        self._jsonSnapshots = snapshots
        self._jsonCephCredentialRevocations = cephCredentialRevocations
        self._jsonDnsZones = dnsZones
        self.optionalSiteUplink = siteUplink
        self.optionalCephCluster = cephCluster
        self.optionalCephObserver = cephObserver
        self.optionalObjectStorage = objectStorage
        self.optionalPrivateObjectStorage = privateObjectStorage
        self.optionalAgentUpdateReview = agentUpdateReview
        self.optionalHostSetupPermission = hostSetupPermission
        self.optionalPreviewedAgentUpdate = previewedAgentUpdate
    }

}

// MARK: - Desired Security Groups

/// One rule of a security group, realized by the topology-authority agent as
/// a single OVN ACL on the group's port group (issue: security groups).
///
/// The peer is at most one of `remoteCIDR` / `remoteGroupId`; both nil means
/// "any". A group peer is carried as the group's id — the agent derives the
/// port-group name (and thus the OVN-generated `$<pg>_ip4`/`_ip6` address-set
/// reference) itself via `OVNNaming`, so naming stays a single-owner concern
/// exactly like floating-IP port names.
public typealias DesiredSecurityGroupRule = Strato_Agent_V1_DesiredSecurityGroupRule
extension Strato_Agent_V1_DesiredSecurityGroupRule {

    public init(
        id: UUID,
        direction: String,
        ethertype: String,
        protocolName: String? = nil,
        portRangeMin: Int? = nil,
        portRangeMax: Int? = nil,
        remoteCIDR: String? = nil,
        remoteGroupId: UUID? = nil,
        log: Bool = false
    ) {
        self.init()
        self._jsonId = id
        self._jsonDirection = direction
        self._jsonEthertype = ethertype
        self._jsonProtocolName = protocolName
        self._jsonPortRangeMin = portRangeMin
        self._jsonPortRangeMax = portRangeMax
        self._jsonRemoteCIDR = remoteCIDR
        self._jsonRemoteGroupId = remoteGroupId
        self._jsonLog = log
    }

}

/// The state the control plane wants one security group to be in: an OVN port
/// group carrying one ACL per rule. `generation` is bumped on every rule
/// mutation; the agent replaces the port group's ACL set only when the stored
/// generation differs, so replayed or reordered syncs can never resurrect old
/// rules (the `LogicalNetwork.generation` pattern).
public typealias DesiredSecurityGroup = Strato_Agent_V1_DesiredSecurityGroup
extension Strato_Agent_V1_DesiredSecurityGroup {

    public init(id: UUID, generation: Int64, rules: [DesiredSecurityGroupRule]) {
        self.init()
        self._jsonId = id
        self._jsonGeneration = generation
        self._jsonRules = rules
    }

}

// MARK: - Desired Network ACLs

/// One ordered, stateless rule in a network-level ACL (STR-33).
///
/// Rules are evaluated independently for ingress and egress in ascending
/// `ruleNumber` order. The topology-authority agent owns the mapping from that
/// stable API ordering to OVN tiers and priorities; the wire deliberately does
/// not expose backend-specific priority values.
public typealias DesiredNetworkACLRule = Strato_Agent_V1_DesiredNetworkACLRule
extension Strato_Agent_V1_DesiredNetworkACLRule {

    public init(
        id: UUID,
        ruleNumber: Int,
        direction: String,
        ethertype: String,
        action: String,
        protocolName: String? = nil,
        portRangeMin: Int? = nil,
        portRangeMax: Int? = nil,
        remoteCIDR: String
    ) {
        self.init()
        self._jsonId = id
        self._jsonRuleNumber = ruleNumber
        self._jsonDirection = direction
        self._jsonEthertype = ethertype
        self._jsonAction = action
        self._jsonProtocolName = protocolName
        self._jsonPortRangeMin = portRangeMin
        self._jsonPortRangeMax = portRangeMax
        self._jsonRemoteCIDR = remoteCIDR
    }

}

/// The one network ACL attached to a logical network.
///
/// The control plane bumps `generation` for every rule mutation. The agent
/// realizes the whole ordered rule set as one fail-closed replacement, never as
/// an imperative per-rule edit.
public typealias DesiredNetworkACL = Strato_Agent_V1_DesiredNetworkACL
extension Strato_Agent_V1_DesiredNetworkACL {

    public init(id: UUID, generation: Int64, rules: [DesiredNetworkACLRule]) {
        self.init()
        self._jsonId = id
        self._jsonGeneration = generation
        self._jsonRules = rules
    }

}

// MARK: - Desired Network State

/// One floating IP the agent should realize as a `dnat_and_snat` NAT rule on
/// the network's logical router (issue #344): traffic to `externalIP` is
/// DNAT'd to the VM's fixed `logicalIP`, and the VM's outbound traffic is
/// SNAT'd to `externalIP` (overriding the router's subnet-wide SNAT).
///
/// `vmId`/`nicIndex` identify the NIC's logical switch port so the agent can
/// program *distributed* NAT (`logical_port` + `external_mac`): the FIP is
/// then handled on the chassis hosting the VM rather than hairpinning through
/// the gateway chassis. The port name is derived agent-side (`OVNNaming`), not
/// carried on the wire, so naming stays a single-owner concern.
public typealias DesiredFloatingIP = Strato_Agent_V1_DesiredFloatingIP
extension Strato_Agent_V1_DesiredFloatingIP {

    public init(
        externalIP: String, logicalIP: String, vmId: UUID? = nil, nicIndex: Int? = nil
    ) {
        self.init()
        self._jsonExternalIP = externalIP
        self._jsonLogicalIP = logicalIP
        self._jsonVmId = vmId
        self._jsonNicIndex = nicIndex
    }

}

/// One listener on an OVN-native L4 load balancer (STR-28). The control plane
/// keeps listeners separate so high-churn backend membership never requires a
/// read-modify-write of this stable port mapping.
public typealias DesiredLoadBalancerListener = Strato_Agent_V1_DesiredLoadBalancerListener
extension Strato_Agent_V1_DesiredLoadBalancerListener {

    public init(id: UUID, port: Int, backendPort: Int) {
        self.init()
        self._jsonId = id
        self._jsonPort = port
        self._jsonBackendPort = backendPort
    }

}

/// One backend address for a desired load balancer. VM identity is carried
/// only for on-platform NICs, allowing the agent to derive the stable OVN LSP
/// name used by health-check `ip_port_mappings`. Off-platform targets have an
/// address but no VM, NIC, or member switch.
public typealias DesiredLoadBalancerBackend = Strato_Agent_V1_DesiredLoadBalancerBackend
extension Strato_Agent_V1_DesiredLoadBalancerBackend {

    public init(
        id: UUID,
        ipAddress: String,
        vmId: UUID? = nil,
        nicIndex: Int? = nil,
        networkId: UUID? = nil,
        healthCheckSourceIP: String? = nil
    ) {
        self.init()
        self._jsonId = id
        self._jsonIpAddress = ipAddress
        self._jsonVmId = vmId
        self._jsonNicIndex = nicIndex
        self._jsonNetworkId = networkId
        self._jsonHealthCheckSourceIP = healthCheckSourceIP
    }

}

public typealias DesiredLoadBalancerHealthCheck = Strato_Agent_V1_DesiredLoadBalancerHealthCheck
extension Strato_Agent_V1_DesiredLoadBalancerHealthCheck {

    public init(
        enabled: Bool,
        intervalSeconds: Int,
        timeoutSeconds: Int,
        successThreshold: Int,
        failureThreshold: Int
    ) {
        self.init()
        self._jsonEnabled = enabled
        self._jsonIntervalSeconds = intervalSeconds
        self._jsonTimeoutSeconds = timeoutSeconds
        self._jsonSuccessThreshold = successThreshold
        self._jsonFailureThreshold = failureThreshold
    }

}

/// A first-class Strato L4 load balancer, keyed by its resource UUID rather
/// than its mutable display name. Omission from an authoritative network sync
/// means the owner-tagged OVN row must be removed.
public typealias DesiredLoadBalancer = Strato_Agent_V1_DesiredLoadBalancer
extension Strato_Agent_V1_DesiredLoadBalancer {

    public init(
        id: UUID,
        name: String,
        vip: String,
        protocolName: String,
        generation: Int64,
        healthCheck: DesiredLoadBalancerHealthCheck,
        listeners: [DesiredLoadBalancerListener],
        backends: [DesiredLoadBalancerBackend]
    ) {
        self.init()
        self._jsonId = id
        self._jsonName = name
        self._jsonVip = vip
        self._jsonProtocolName = protocolName
        self._jsonGeneration = generation
        self._jsonHealthCheck = healthCheck
        self._jsonListeners = listeners
        self._jsonBackends = backends
    }

}

/// The state the control plane wants a logical network to be in on an agent.
///
/// Networking used to reach the agent only as a side effect of `VMSpec.networks`
/// during VM create, so routers/NAT had nowhere to live. This makes the network
/// (and its L3 router + uplink) a first-class entry in the desired-state sync,
/// reconciled level-triggered just like VMs: a network omitted from the list
/// should not exist on the agent.
///
/// Router scope is per-project: every network in the same project shares one
/// logical router (giving cross-switch east-west), keyed by `routerKey`. Two
/// projects never share a router, which is what makes it safe for them to use
/// the same subnet (issue #765).
public typealias DesiredNetworkState = Strato_Agent_V1_DesiredNetworkState
extension Strato_Agent_V1_DesiredNetworkState {

    public init(
        networkId: UUID,
        name: String,
        subnet: String?,
        gateway: String?,
        subnet6: String? = nil,
        gateway6: String? = nil,
        routerMAC: String? = nil,
        routerKey: String,
        externalAccess: Bool,
        dhcpEnabled: Bool = false,
        dnsServers: [String] = [],
        domainName: String? = nil,
        leaseTime: Int? = nil,
        metadataEnabled: Bool = false,
        resolverEnabled: Bool? = nil,
        resolverAddresses: [String]? = nil,
        generation: Int64,
        floatingIPs: [DesiredFloatingIP] = [],
        loadBalancers: [DesiredLoadBalancer] = [],
        networkACLs: [DesiredNetworkACL]? = nil,
        uplinkAddress: String? = nil,
        uplinkAddress6: String? = nil,
        uplinkMoveAttempt: UInt32? = nil
    ) {
        self.init()
        self._jsonNetworkId = networkId
        self._jsonName = name
        // Present but empty without IPv4: see the field's comment in the schema.
        self._jsonSubnet = subnet ?? ""
        self._jsonGateway = gateway
        self._jsonSubnet6 = subnet6
        self._jsonGateway6 = gateway6
        self.optionalRouterMac = routerMAC
        self._jsonRouterKey = routerKey
        self._jsonExternalAccess = externalAccess
        self._jsonDhcpEnabled = dhcpEnabled
        self._jsonDnsServers = dnsServers
        self._jsonDomainName = domainName
        self._jsonLeaseTime = leaseTime
        self._jsonMetadataEnabled = metadataEnabled
        self._jsonResolverEnabled = resolverEnabled
        self._jsonResolverAddresses = resolverAddresses
        self._jsonGeneration = generation
        self._jsonFloatingIPs = floatingIPs
        self._jsonLoadBalancers = loadBalancers
        self._jsonNetworkACLs = networkACLs
        self._jsonUplinkAddress = uplinkAddress
        self._jsonUplinkAddress6 = uplinkAddress6
        self.optionalUplinkMoveAttempt = uplinkMoveAttempt
    }
}

// MARK: - Desired DNS zones

/// One resource record set inside a zone: an owner name, a type, and every
/// value published at that name for that type (STR-39).
///
/// Typed rather than pre-flattened into the `name → addresses` map OVN's `DNS`
/// table takes, for two reasons. Realization is meant to be a swappable driver
/// — the OVN writer joins a name's A and AAAA values into one space-separated
/// string, while a zone file keeps them apart — and only the *receiver* can say
/// which types its backend can express, which is what lets the agent report the
/// ones it had to skip instead of the control plane silently dropping them.
///
/// `type` is a string, not an enum, on the `DesiredSecurityGroupRule.direction`
/// precedent: a record type from a newer control plane must decode into an
/// entry this agent ignores, never fail the whole sync.
public typealias DesiredDNSRecord = Strato_Agent_V1_DesiredDNSRecord
extension Strato_Agent_V1_DesiredDNSRecord {

    public init(name: String, type: String, values: [String], ttl: Int = 300) {
        self.init()
        self._jsonName = name
        self._jsonType = type
        self._jsonValues = values
        self._jsonTtl = ttl
    }

}

/// A DNS zone the receiving agent should realize (STR-39, roadmap #769).
///
/// This rides the **network-level carrier, not `NetworkSpec`**: DNS and DHCP
/// edits deliberately don't bump VM generations, so a converged VM never
/// re-realizes its NICs and would never see a record change. The
/// level-triggered network reconcile is what converges these rows, exactly as
/// it does `DHCP_Options`.
///
/// A zone's contents span every VM on every attached network across *all*
/// agents, so `records` is assembled from the whole fleet rather than from the
/// receiving agent's own workloads. That has been true since v36 and is what
/// makes the two realizations below able to share one payload.
///
/// ## Two backends, two audiences
///
/// The **OVN `DNS` table** (v36) is switch-scoped topology written into the
/// shared northbound database, so only the site's topology authority may write
/// it — two level-triggered writers would fight over one row. `networkIds`
/// carries the networks that agent authors.
///
/// The **per-network resolver** (v37, STR-40) is not topology: a CoreDNS runs
/// in the host namespace of every host with a local NIC on the network, serving
/// the zones attached to that network from a server block bound to its own
/// address pair (ADR 0008). So from v37 a zone is sent
/// to any agent that either authors an attached network *or* runs a workload
/// on one, and `networkIds` is the union of both. An agent realizes the OVN
/// half only for the networks it actually authors, which it already knows from
/// `DesiredStateMessage.networksAuthoritative`.
public typealias DesiredDNSZone = Strato_Agent_V1_DesiredDNSZone
extension Strato_Agent_V1_DesiredDNSZone {

    public init(
        zoneId: UUID, zoneName: String, networkIds: [UUID], records: [DesiredDNSRecord],
        recordsHash: String
    ) {
        self.init()
        self._jsonZoneId = zoneId
        self._jsonZoneName = zoneName
        self._jsonNetworkIds = networkIds
        self._jsonRecords = records
        self._jsonRecordsHash = recordsHash
    }

}

// MARK: - Observed VM State

/// How the agent will treat a reported convergence failure on later syncs.
///
/// Optional on observed resource entries for wire compatibility: an older
/// agent does not send it, and the control plane must keep its historical
/// terminal-failure behavior in that case. `waitingOnDependency` never reaches
/// an observed error at all, so it has no wire case.
public typealias ObservedFailureClassification = Strato_Agent_V1_ObservedFailureClassification
extension Strato_Agent_V1_ObservedFailureClassification: Codable {

    public var protocolValue: String {
        switch self {
        case .transient: return "transient"
        case .permanent: return "permanent"
        case .blocked: return "blocked"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "transient": self = .transient
        case "permanent": self = .permanent
        case "blocked": self = .blocked
        default: return nil
        }
    }

    public init(from decoder: any Swift.Decoder) throws {
        self = try LegacyJSONEnum.decode(from: decoder, using: Self.init(rawValue:))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try LegacyJSONEnum.encode(self, as: protocolValue, to: encoder)
    }
}

/// One VM's state as actually observed on an agent.
public typealias ObservedVMState = Strato_Agent_V1_ObservedVMState
extension Strato_Agent_V1_ObservedVMState {

    public init(
        vmId: UUID,
        status: VMStatus,
        observedGeneration: Int64,
        convergencePhase: String? = nil,
        lastError: String? = nil,
        failedGeneration: Int64? = nil,
        failureClassification: ObservedFailureClassification? = nil,
        guestInfo: GuestInfo? = nil,
        guestAgentObservation: GuestAgentObservation? = nil,
        guestIdentityObservation: GuestIdentityObservation? = nil,
        guestConfigObservation: GuestConfigObservation? = nil,
        guestConfigFailedGeneration: Int64? = nil,
        memoryStats: VMMemoryStats? = nil,
        resourceTelemetry: WorkloadResourceTelemetry? = nil,
        appliedNetworkInterfaceIds: [UUID]? = nil
    ) {
        self.init()
        self._jsonVmId = vmId
        self._jsonStatus = status
        self._jsonObservedGeneration = observedGeneration
        self._jsonConvergencePhase = convergencePhase
        self._jsonLastError = lastError
        self._jsonFailedGeneration = failedGeneration
        self._jsonFailureClassification = failureClassification
        self._jsonGuestInfo = guestInfo
        self._jsonGuestAgentObservation = guestAgentObservation
        self.optionalGuestIdentityObservation = guestIdentityObservation
        self._jsonGuestConfigObservation = guestConfigObservation
        self._jsonGuestConfigFailedGeneration = guestConfigFailedGeneration
        self._jsonMemoryStats = memoryStats
        self._jsonResourceTelemetry = resourceTelemetry
        self._jsonAppliedNetworkInterfaceIds = appliedNetworkInterfaceIds
    }

}

// MARK: - Observed Sandbox State

/// One sandbox's state as actually observed on an agent. Field semantics match
/// `ObservedVMState` (see the doc comments there for the generation/error
/// contract); `exitCode` is the sandbox-specific addition.
public typealias ObservedSandboxState = Strato_Agent_V1_ObservedSandboxState
extension Strato_Agent_V1_ObservedSandboxState {

    public init(
        sandboxId: UUID,
        status: SandboxStatus,
        observedGeneration: Int64,
        convergencePhase: String? = nil,
        lastError: String? = nil,
        failedGeneration: Int64? = nil,
        failureClassification: ObservedFailureClassification? = nil,
        exitCode: Int? = nil,
        resourceTelemetry: WorkloadResourceTelemetry? = nil,
        idleActivity: SandboxIdleActivityReport? = nil,
        suspension: SandboxSuspensionEvidence? = nil,
        suspensionStorageReservedBytes: Int64? = nil,
        suspensionStorageEstimateBytes: Int64? = nil
    ) {
        self.init()
        self._jsonSandboxId = sandboxId
        self._jsonStatus = status
        self._jsonObservedGeneration = observedGeneration
        self._jsonConvergencePhase = convergencePhase
        self._jsonLastError = lastError
        self._jsonFailedGeneration = failedGeneration
        self._jsonFailureClassification = failureClassification
        self._jsonExitCode = exitCode
        self._jsonResourceTelemetry = resourceTelemetry
        self._jsonIdleActivity = idleActivity
        self._jsonSuspension = suspension
        self._jsonSuspensionStorageReservedBytes = suspensionStorageReservedBytes
        self._jsonSuspensionStorageEstimateBytes = suspensionStorageEstimateBytes
    }

}

// MARK: - Observed Volume State

/// One volume's state as actually observed on an agent (ADR 0001 stage 5,
/// STR-148). Field semantics for the convergence metadata match
/// `ObservedVMState` — see the doc comments there.
///
/// `sizeBytes` was deliberately absent until STR-199, on the grounds that
/// reading a volume's virtual size meant a `qemu-img info` subprocess per
/// volume per report. That cost is no longer hypothetical *or* avoidable: the
/// agent's planner needs the same number to decide whether a grow is
/// outstanding, so it already computes and caches one per volume — every write
/// path records the size it produced, and the probe fires only for a volume
/// this process has not seen written. Reporting it adds no work at all.
///
/// ADR stage 7 (STR-149) settled the same question for the rest of what
/// `volume_info` used to return, and settled it the same way: nothing was
/// added. Format, disk attachment and VM attachment were already here; allocated bytes, the
/// dirty flag and the encryption flag have no reader, and allocation in
/// particular moves with every guest write, so it cannot be cached the way
/// virtual size can and would cost a subprocess per volume per report. A
/// per-volume usage surface — sampled on its own cadence, off the convergence
/// path — is the right home for those if a reader ever appears.
public typealias ObservedVolumeState = Strato_Agent_V1_ObservedVolumeState
extension Strato_Agent_V1_ObservedVolumeState {

    public init(
        volumeId: UUID,
        present: Bool,
        attachment: DiskAttachment? = nil,
        sizeBytes: Int64? = nil,
        attachedVMId: UUID? = nil,
        observedGeneration: Int64,
        convergencePhase: String? = nil,
        lastError: String? = nil,
        failedGeneration: Int64? = nil,
        failureClassification: ObservedFailureClassification? = nil,
        ioLimits: VolumeIOLimits? = nil,
        blockPolicy: AppliedBlockDevicePolicy? = nil,
        ioObservedRate: VolumeIOObservedRate? = nil,
        restoreGeneration: Int64? = nil
    ) {
        self.init()
        self._jsonVolumeId = volumeId
        self._jsonPresent = present
        self._jsonAttachment = attachment
        self._jsonSizeBytes = sizeBytes
        self._jsonAttachedVMId = attachedVMId
        self._jsonObservedGeneration = observedGeneration
        self._jsonConvergencePhase = convergencePhase
        self._jsonLastError = lastError
        self._jsonFailedGeneration = failedGeneration
        self._jsonFailureClassification = failureClassification
        self._jsonIoLimits = ioLimits
        self._jsonBlockPolicy = blockPolicy
        self._jsonIoObservedRate = ioObservedRate
        self.optionalRestoreGeneration = restoreGeneration
    }

}

// MARK: - Observed Agent Update Status

/// Why an agent is not converging on the sync's `DesiredAgentUpdate`
/// (issue #434), reported back on the observed-state report so the control
/// plane's rollout can distinguish "waiting on a precondition" from "the
/// update itself failed" instead of timing both out identically.
public typealias ObservedAgentUpdateStatus = Strato_Agent_V1_ObservedAgentUpdateStatus
extension Strato_Agent_V1_ObservedAgentUpdateStatus {
    /// A precondition currently prevents the attempt (containerized install,
    /// in-flight reconcile work). Transient from the rollout's perspective:
    /// the agent re-evaluates on every sync.
    public static let dispositionBlocked = "blocked"
    /// The update was attempted and did not take (download, checksum, probe,
    /// or swap failure — or the installed artifact did not change the
    /// version). The agent will not retry this artifact until somebody assigns
    /// the update again, so the rollout should halt rather than wait.
    public static let dispositionFailed = "failed"
    /// The agent is changing its host, as part of the update or as its own turn.
    /// Nothing is in the way, so the rollout must wait for it instead of parking
    /// it. A control plane that doesn't know this reads it as `blocked`.
    public static let dispositionSettingUpHost = "setting_up_host"

    public init(targetVersion: String, disposition: String, reason: String, assignedAtMs: Int64? = nil) {
        self.init()
        self._jsonTargetVersion = targetVersion
        self._jsonDisposition = disposition
        self._jsonReason = reason
        self._jsonAssignedAtMs = assignedAtMs
    }

}

// MARK: - Unrecognized workloads

/// A workload an agent holds that the last desired-state sync did not list
/// (STR-98).
///
/// The agent **holds** it — running, untouched, adopted into no desired
/// generation — and reports it here so the control plane can decide. A row
/// that still exists means an assembler or scoping bug and must never
/// authorize teardown; no row at all earns a `DesiredWorkloadTombstone` on a
/// later sync.
public typealias UnrecognizedWorkload = Strato_Agent_V1_UnrecognizedWorkload
extension Strato_Agent_V1_UnrecognizedWorkload {

    public init(kind: WorkloadKind, workloadId: UUID, observedGeneration: Int64, status: String? = nil) {
        self.init()
        self._jsonKind = kind
        self._jsonWorkloadId = workloadId
        self._jsonObservedGeneration = observedGeneration
        self._jsonStatus = status
    }

}

/// One artifact the control plane asked an agent to remove and the agent has
/// verified is not on its host (STR-386).
///
/// Omission from a report's full lists says only that the agent does not see
/// the artifact. This says it looked because it was asked to delete it, which
/// is what lets the control plane's inventory guard accept a finished deletion
/// from an agent that restarted before reporting it.
public typealias ConfirmedWorkloadAbsence = Strato_Agent_V1_ConfirmedWorkloadAbsence
extension Strato_Agent_V1_ConfirmedWorkloadAbsence {

    public init(kind: WorkloadKind, workloadId: UUID, generation: Int64) {
        self.init()
        self._jsonKind = kind
        self._jsonWorkloadId = workloadId
        self._jsonGeneration = generation
    }

}

/// Why an agent refused to converge the teardowns a sync authorized (STR-98
/// phase 2): the blast-radius guard tripped.
///
/// Reported so the refusal reaches operators through the plumbing that already
/// exists, rather than living only in an agent log nobody is watching. The
/// agent keeps converging everything else in the sync.
public typealias ObservedTeardownRefusal = Strato_Agent_V1_ObservedTeardownRefusal
extension Strato_Agent_V1_ObservedTeardownRefusal {

    public init(syncId: String, requestedTeardowns: Int, presentWorkloads: Int, reason: String) {
        self.init()
        self._jsonSyncId = syncId
        self._jsonRequestedTeardowns = requestedTeardowns
        self._jsonPresentWorkloads = presentWorkloads
        self._jsonReason = reason
    }

}

/// Agent → control plane: what the agent's durable workload manifest — its
/// only memory of what it is running — was able to tell it at startup
/// (STR-138).
///
/// Sent only when there is something wrong to say; nil is the steady state.
public typealias ObservedManifestStatus = Strato_Agent_V1_ObservedManifestStatus
extension Strato_Agent_V1_ObservedManifestStatus {

    public init(
        inventoryComplete: Bool,
        quarantinedEntries: Int,
        reason: String
    ) {
        self.init()
        self._jsonInventoryComplete = inventoryComplete
        self._jsonQuarantinedEntries = quarantinedEntries
        self._jsonReason = reason
    }

}

// MARK: - Observed Network Fabric State

/// Whether one desired network-fabric object was realized by the reporting
/// agent. Reports are statements about the agent's own OVSDB writes, not packet
/// probes: `.active` means the requested writes and the verification read
/// completed, while `.error` preserves a failed attempt for the control plane.
public typealias ObservedNetworkFabricStatus = Strato_Agent_V1_ObservedNetworkFabricStatus
extension Strato_Agent_V1_ObservedNetworkFabricStatus: Codable {

    public var protocolValue: String {
        switch self {
        case .active: return "active"
        case .error: return "error"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "error": self = .error
        default: return nil
        }
    }

    public init(from decoder: any Swift.Decoder) throws {
        self = try LegacyJSONEnum.decode(from: decoder, using: Self.init(rawValue:))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try LegacyJSONEnum.encode(self, as: protocolValue, to: encoder)
    }
}

/// What the site's OVN topology authority observed after reconciling one
/// logical network. Optional at the report level because a non-authority has no
/// opinion about shared topology; an empty list is an authoritative opinion
/// about an empty desired set.
public typealias ObservedNetworkState = Strato_Agent_V1_ObservedNetworkState
extension Strato_Agent_V1_ObservedNetworkState {

    public init(
        id: UUID,
        observedGeneration: Int64,
        status: ObservedNetworkFabricStatus,
        lastError: String? = nil,
        failedGeneration: Int64? = nil,
        failureClassification: ObservedFailureClassification? = nil
    ) {
        self.init()
        self._jsonId = id
        self._jsonObservedGeneration = observedGeneration
        self._jsonStatus = status
        self._jsonLastError = lastError
        self._jsonFailedGeneration = failedGeneration
        self._jsonFailureClassification = failureClassification
    }

}

public typealias ObservedUplinkSwitch = Strato_Agent_V1_ObservedUplinkSwitch
extension Strato_Agent_V1_ObservedUplinkSwitch {
    public init(isShared: Bool, failedMoveAttempt: UInt32? = nil, moveError: String? = nil) {
        self.init()
        self.isShared = isShared
        self.optionalFailedMoveAttempt = failedMoveAttempt
        self.optionalMoveError = moveError
    }
}

/// What the site's OVN topology authority observed after reconciling one
/// security group's port group and ACLs. A group can be realized by more than
/// one site; each report remains scoped to its reporting authority and the
/// control plane is responsible for combining those opinions.
public typealias ObservedSecurityGroupState = Strato_Agent_V1_ObservedSecurityGroupState
extension Strato_Agent_V1_ObservedSecurityGroupState {

    public init(
        id: UUID,
        observedGeneration: Int64,
        status: ObservedNetworkFabricStatus,
        lastError: String? = nil,
        failedGeneration: Int64? = nil,
        failureClassification: ObservedFailureClassification? = nil
    ) {
        self.init()
        self._jsonId = id
        self._jsonObservedGeneration = observedGeneration
        self._jsonStatus = status
        self._jsonLastError = lastError
        self._jsonFailedGeneration = failedGeneration
        self._jsonFailureClassification = failureClassification
    }

}

/// The result of converging one VM or sandbox port's security-group
/// membership. `securityGroupIds` is the desired set this result belongs to;
/// the control plane compares it with the current attachment rows before
/// applying the result so a delayed report cannot bless a newer membership.
public typealias ObservedPortMembershipState = Strato_Agent_V1_ObservedPortMembershipState
extension Strato_Agent_V1_ObservedPortMembershipState {

    public init(
        interfaceId: UUID,
        portName: String,
        securityGroupIds: [UUID],
        status: ObservedNetworkFabricStatus,
        lastError: String? = nil,
        failureClassification: ObservedFailureClassification? = nil
    ) {
        self.init()
        self._jsonInterfaceId = interfaceId
        self._jsonPortName = portName
        self._jsonSecurityGroupIds = securityGroupIds
        self._jsonStatus = status
        self._jsonLastError = lastError
        self._jsonFailureClassification = failureClassification
    }

}

// MARK: - Observed Load Balancer State

public typealias ObservedLoadBalancerStatus = Strato_Agent_V1_ObservedLoadBalancerStatus
extension Strato_Agent_V1_ObservedLoadBalancerStatus {

    public var protocolValue: String {
        switch self {
        case .pending: return "pending"
        case .active: return "active"
        case .error: return "error"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "pending": self = .pending
        case "active": self = .active
        case "error": self = .error
        default: return nil
        }
    }

}

public typealias ObservedLoadBalancerBackendHealth = Strato_Agent_V1_ObservedLoadBalancerBackendHealth
extension Strato_Agent_V1_ObservedLoadBalancerBackendHealth {

    public var protocolValue: String {
        switch self {
        case .unknown: return "unknown"
        case .online: return "online"
        case .offline: return "offline"
        case .error: return "error"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "unknown": self = .unknown
        case "online": self = .online
        case "offline": self = .offline
        case "error": self = .error
        default: return nil
        }
    }

}

public typealias ObservedLoadBalancerBackend = Strato_Agent_V1_ObservedLoadBalancerBackend
extension Strato_Agent_V1_ObservedLoadBalancerBackend {

    public init(
        id: UUID,
        healthStatus: ObservedLoadBalancerBackendHealth,
        lastCheckedAt: Date? = nil
    ) {
        self.init()
        self._jsonId = id
        self._jsonHealthStatus = healthStatus
        self._jsonLastCheckedAt = lastCheckedAt
    }

}

/// What the site's single OVN author observed after reconciling one native
/// load balancer. Optional at the report level because non-authoritative and
/// pre-v43 agents have no opinion about these project-scoped rows.
public typealias ObservedLoadBalancerState = Strato_Agent_V1_ObservedLoadBalancerState
extension Strato_Agent_V1_ObservedLoadBalancerState {

    public init(
        id: UUID,
        observedGeneration: Int64,
        status: ObservedLoadBalancerStatus,
        lastError: String? = nil,
        backends: [ObservedLoadBalancerBackend] = []
    ) {
        self.init()
        self._jsonId = id
        self._jsonObservedGeneration = observedGeneration
        self._jsonStatus = status
        self._jsonLastError = lastError
        self._jsonBackends = backends
    }

}

/// Agent → control plane: everything the agent actually has, with resources.
///
/// Full-list semantics mirror `DesiredStateMessage`: a VM missing from `vms`
/// does not exist on this agent, which is how deletions are confirmed. Sent
/// immediately after any convergence action and piggybacked on the heartbeat
/// cadence, so state converges quickly after changes but is also periodically
/// re-asserted.
///
/// `manifestStatus` is the one thing that suspends those semantics: an agent
/// that cannot read its manifest sends the report to carry the condition and
/// its resource snapshot, and the lists mean nothing (STR-138).
public typealias ObservedStateReport = Strato_Agent_V1_ObservedStateReport
extension Strato_Agent_V1_ObservedStateReport: WebSocketMessage {
    public var type: MessageType { .observedState }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        agentId: String,
        vms: [ObservedVMState],
        sandboxes: [ObservedSandboxState] = [],
        resources: AgentResources,
        resourceEnforcement: ResourceEnforcementSnapshot? = nil,
        hostResourceTelemetry: HostResourceTelemetry? = nil,
        agentUpdateStatus: ObservedAgentUpdateStatus? = nil,
        unrecognized: [UnrecognizedWorkload] = [],
        teardownRefusal: ObservedTeardownRefusal? = nil,
        manifestStatus: ObservedManifestStatus? = nil,
        volumes: [ObservedVolumeState]? = nil,
        snapshots: [ObservedSnapshotState]? = nil,
        loadBalancers: [ObservedLoadBalancerState]? = nil,
        networks: [ObservedNetworkState]? = nil,
        securityGroups: [ObservedSecurityGroupState]? = nil,
        portMemberships: [ObservedPortMembershipState]? = nil,
        storageDevices: [ObservedStorageDevice]? = nil,
        confirmedAbsences: [ConfirmedWorkloadAbsence]? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonAgentId = agentId
        self._jsonVms = vms
        self._jsonSandboxes = sandboxes
        self._jsonResources = resources
        self._jsonResourceEnforcement = resourceEnforcement
        self._jsonHostResourceTelemetry = hostResourceTelemetry
        self._jsonAgentUpdateStatus = agentUpdateStatus
        self._jsonUnrecognized = unrecognized
        self._jsonTeardownRefusal = teardownRefusal
        self._jsonManifestStatus = manifestStatus
        self._jsonVolumes = volumes
        self._jsonSnapshots = snapshots
        self._jsonLoadBalancers = loadBalancers
        self._jsonNetworks = networks
        self._jsonSecurityGroups = securityGroups
        self._jsonPortMemberships = portMemberships
        self._jsonStorageDevices = storageDevices
        self._jsonConfirmedAbsences = confirmedAbsences
    }

}
