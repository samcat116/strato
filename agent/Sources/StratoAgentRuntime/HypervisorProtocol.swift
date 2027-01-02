import Foundation
import Logging
import StratoAgentCore
import StratoShared

/// Console access points a hypervisor exposes for a VM.
/// A backend may offer a serial socket, a virtio-console socket, a VNC socket,
/// any combination, or none.
///
/// The text and graphics consoles are independent, not ranked: for text,
/// consumers try `serialSocketPath` first and fall back to `consoleSocketPath`;
/// `vncSocketPath` is only ever used for a graphics session and has no
/// fallback, since serial bytes are not an RFB stream (issue #566).
public struct ConsoleEndpoint: Sendable {
    /// Unix socket path for the VM's serial console, if available
    public let serialSocketPath: String?

    /// Unix socket path for the VM's virtio-console, if available
    public let consoleSocketPath: String?

    /// Unix socket path for the VM's VNC server, present only when the VM was
    /// spawned with a graphics console. Absent means the guest is headless —
    /// which is not recoverable without recreating it, since the display device
    /// is fixed in the QEMU process's arguments.
    public let vncSocketPath: String?

    public init(serialSocketPath: String?, consoleSocketPath: String?, vncSocketPath: String? = nil) {
        self.serialSocketPath = serialSocketPath
        self.consoleSocketPath = consoleSocketPath
        self.vncSocketPath = vncSocketPath
    }

    /// True when no socket at all is available
    public var isEmpty: Bool {
        serialSocketPath == nil && consoleSocketPath == nil && vncSocketPath == nil
    }
}

/// What a completed full-VM checkpoint captured (issue #564), for the control
/// plane's snapshot record.
public struct VMCheckpointReport: Sendable {
    /// Bytes of guest RAM + device state the backend wrote, or nil when it
    /// reported no size for the checkpoint it just took. Nil is "unknown",
    /// never "empty".
    public let vmStateSizeBytes: Int64?
    /// Backend-native names of the storage the checkpoint spans, for
    /// diagnostics.
    public let deviceNodes: [String]
    /// The hypervisor build that captured the checkpoint. A restore needs a
    /// compatible one.
    public let hypervisorVersion: String?

    public init(vmStateSizeBytes: Int64?, deviceNodes: [String], hypervisorVersion: String?) {
        self.vmStateSizeBytes = vmStateSizeBytes
        self.deviceNodes = deviceNodes
        self.hypervisorVersion = hypervisorVersion
    }
}

/// Protocol defining the interface for hypervisor services
/// Both LibvirtService and FirecrackerService conform to this protocol
public protocol HypervisorService: Actor, Sendable {
    func resourceEnforcementEvidence(
        vmId: String, application: ResourceEnforcementProducer.Application,
        desired: BurstableResourceLimits
    ) async -> WorkloadResourceLimitsEvidence
    func resourceLimitsEvidence(vmId: String, desired: BurstableResourceLimits) async -> WorkloadResourceLimitsEvidence
    /// The type of hypervisor
    var hypervisorType: HypervisorType { get }

    /// Creates a VM from a hypervisor-neutral spec. The service translates the
    /// spec into its driver-native configuration (paths, sockets, machine types).
    ///
    /// Network attachments are resolved by the agent's `NetworkOrchestrator`
    /// before this call and torn down by it after `deleteVM` — drivers only
    /// translate each `NetworkAttachment` into their native NIC configuration,
    /// throwing `HypervisorServiceError.notSupported` for kinds their backend
    /// cannot realize.
    /// - Parameters:
    ///   - vmId: Unique identifier for the VM
    ///   - spec: Hypervisor-neutral VM specification
    ///   - imageInfo: Optional image info for disk caching
    ///   - networkAttachments: Host-realized NICs, in `spec.networks` order
    ///   - vsockCID: Host-global CID reserved for this VM, present only when
    ///     `spec.needsGuestVsock` and the backend uses the host namespace.
    ///   - metadata: What the control plane publishes about this instance, from
    ///     the desired-state sync. A driver's guest-bootstrap media renders from
    ///     it — today only the hostname, which the seed ISO must agree with
    ///     because the same value is what the VM's DNS zone is assembled from
    ///     (STR-177). Guest-provisioning *payloads* still come from the spec:
    ///     `sshAuthorizedKeys`/`userData` are duplicated here for the running
    ///     guest to re-read, not for boot. Nil when the control plane sent none
    ///     (pre-STR-51), which is not an instruction — just nothing to render.
    func createVM(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo?, networkAttachments: [ResolvedNetworkAttachment],
        metadata: InstanceMetadata?, vsockCID: UInt32?
    ) async throws

    /// Replaces any backend-local metadata snapshot for a managed VM.
    ///
    /// Network-served backends read from `MetadataStore` directly and use the
    /// default no-op. Firecracker overrides this because MMDS holds its own
    /// copy inside the VMM process; nil means replace that copy with an empty
    /// store, never retain the previous document.
    func refreshInstanceMetadata(vmId: String, metadata: InstanceMetadata?) async throws

    /// Restores backend-local knowledge of the immutable metadata interface
    /// policy after adopting a surviving VM. The manifest remains the source
    /// of truth; this only reconnects a new service instance to policy already
    /// installed in the old hypervisor process.
    func restoreMetadataInterfaceInventory(vmId: String, interfaces: [String]) async

    /// Rebuilds the backend process so its immutable per-interface metadata
    /// policy matches `networkAttachments`, leaving the VM created but not
    /// booted. The caller restores the desired power state in later reconcile
    /// steps.
    ///
    /// Firecracker implements this because its MMDS interface allow-list can
    /// only be configured before boot. Other backends reject the operation;
    /// their metadata transport is not configured through this seam.
    func reconfigureMetadataInterfaces(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo?,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?
    ) async throws

    /// Makes whatever stored configuration this backend holds for a *stopped*
    /// VM able to satisfy `spec`, before the boot that will read it (STR-187).
    ///
    /// A backend that rebuilds a VM from its spec on every spawn needs nothing
    /// here — that is what its spawn already does, and the default is a no-op
    /// for exactly those backends. It exists
    /// for `LibvirtService`, where the domain document is written at create and
    /// the next boot reads *that* rather than the spec: a VM's hot-plug slots,
    /// its memory headroom, and its vCPU maximum would otherwise remain whatever
    /// an older definition recorded.
    ///
    /// Called before `bootVM` or a stopped-domain resize, and **never for a VM
    /// being created**, whose configuration was built from this spec moments
    /// earlier. Boot treats it as best effort, since a VM that comes up at the
    /// ceiling it already had is strictly better than one that does not come up;
    /// a stopped resize treats failure as incomplete convergence. What the
    /// rewrite could not deliver surfaces where it is actionable — on the attach
    /// or resize that wanted it.
    ///
    /// - Parameters:
    ///   - vmId: The VM identifier
    ///   - spec: The desired spec this boot is converging on
    func redefineVM(vmId: String, spec: VMSpec) async throws

    /// Converges a persistent backend's disk boot metadata before the VM's next
    /// start or restart. Backends that rebuild their VM from the current spec
    /// on every spawn have no stored definition and use the default no-op.
    ///
    /// Unlike `redefineVM`, this is required rather than best effort: booting
    /// after a failed rewrite can make a VM start from the wrong volume while
    /// the reconciliation still appears successful.
    func convergeDiskBootOrder(vmId: String, volumes: [VolumeSpec]) async throws

    /// Gives a stopped persistent VM the CPU type of `spec`, before its next
    /// start (STR-413). Required, like the disk boot order.
    func convergeCPUType(vmId: String, spec: VMSpec) async throws

    /// Rewrites a stopped persistent domain with the freshly probed block
    /// policy that its next boot will use. Backends without persistent domain
    /// XML use the default no-op.
    func convergeDiskBlockPolicies(vmId: String, volumes: [VolumeSpec]) async throws

    /// Converges guest-bootstrap state that a persistent backend created with
    /// an older agent before a stopped VM boots. Backends that rebuild their
    /// process from the current spec have no stored bootstrap state and use the
    /// default no-op.
    ///
    /// Unlike `redefineVM`, this is required rather than best effort: booting
    /// with a stale IMDS seed or datasource hint can leave cloud-init degraded
    /// while the VM itself appears healthy.
    func convergeGuestBootstrap(
        vmId: String, spec: VMSpec,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?
    ) async throws

    /// Converges the backend's process-memory ceiling before a boot. Backends
    /// without a persistent VMM process definition use the default no-op;
    /// libvirt treats this as required whenever cgroup memory support exists.
    func ensureMemoryCeiling(vmId: String, spec: VMSpec) async throws

    /// Boots (starts) a VM
    /// - Parameter vmId: The VM identifier
    func bootVM(vmId: String) async throws

    /// Shuts down a VM gracefully
    /// - Parameter vmId: The VM identifier
    func shutdownVM(vmId: String) async throws

    /// Reboots a VM
    /// - Parameter vmId: The VM identifier
    func rebootVM(vmId: String) async throws

    /// Pauses a running VM
    /// - Parameter vmId: The VM identifier
    func pauseVM(vmId: String) async throws

    /// Resumes a paused VM
    /// - Parameter vmId: The VM identifier
    func resumeVM(vmId: String) async throws

    /// Deletes a VM and cleans up resources
    /// - Parameter vmId: The VM identifier
    func deleteVM(vmId: String) async throws

    /// Removes what the VM left on this host, for a delete that has no session
    /// to tear down (STR-179).
    ///
    /// `deleteVM` is the normal route and reclaims the same state on its way
    /// out. This is for the one path that cannot reach it: an orphan whose
    /// re-adoption reported the hypervisor process *gone*, so there is nothing
    /// to destroy — while its boot disk, cloud-init ISO and the rest of its
    /// directory are still on the host. That delete then drops the VM's
    /// manifest entry, the last thing on the host that knows the VM was ever
    /// here, so anything left behind is leaked for good.
    ///
    /// Callers must hold that evidence: this unlinks the disk a live guest
    /// would still be running from. Best-effort and non-throwing — the delete
    /// releases the manifest entry either way, so a failure here is loud in
    /// the log rather than something a caller can act on — and a backend with
    /// nothing on disk implements it as a no-op.
    /// - Parameter vmId: The VM identifier
    func reclaimVMDirectory(vmId: String) async

    /// Gets the current status of a VM
    /// - Parameter vmId: The VM identifier
    /// - Returns: The current VM status
    func getVMStatus(vmId: String) async throws -> VMStatus

    /// Returns the console access points for a VM, or nil if none exist yet
    /// (e.g. the VM is not running).
    /// - Parameter vmId: The VM identifier
    /// - Throws: `HypervisorServiceError.notSupported` if this backend has no
    ///   console mechanism at all
    func consoleEndpoint(vmId: String) async throws -> ConsoleEndpoint?

    /// Attaches a disk to a VM and persists the complete next-boot disk order.
    /// `orderedBootVolumeIds` contains every explicitly ordered volume in the
    /// same total order as `VMSpec.volumes`; drivers derive their native dense
    /// positive orders from its positions rather than copying API integers.
    /// - Throws: `HypervisorServiceError.notSupported` if this backend cannot
    ///   hot-plug disks
    func attachDisk(
        vmId: String, volumeId: String, attachment: DiskAttachment, deviceName: String,
        readonly: Bool, blockPolicy: AppliedBlockDevicePolicy?,
        orderedBootVolumeIds: [String], ioLimits: VolumeIOLimits?
    ) async throws

    /// Reads the installed driver policy, including after an interrupted attach.
    func diskBlockPolicy(vmId: String, volumeId: String, requestedMode: VolumeBlockMode)
        async throws -> AppliedBlockDevicePolicy

    /// Replaces both absolute I/O ceilings for an already attached disk and
    /// persists them for the next boot. Nil clears both dimensions.
    func setDiskIOLimits(vmId: String, volumeId: String, limits: VolumeIOLimits?) async throws

    /// Reads the ceilings the backend is actually enforcing. A successful
    /// uncapped read returns a present-but-empty value; failure is thrown so
    /// callers never turn silence into an applied echo.
    func diskIOLimits(vmId: String, volumeId: String) async throws -> VolumeIOLimits

    /// Cumulative live-domain I/O counters and the domain incarnation that
    /// produced them. Nil is normal for a stopped domain or a backend without
    /// observable counters.
    func diskIOCounterSample(vmId: String, volumeId: String) async -> VolumeIOCounterSample?

    /// Detaches a disk from a running VM (hot-unplug)
    /// - Throws: `HypervisorServiceError.notSupported` if this backend cannot
    ///   hot-unplug disks
    func detachDisk(vmId: String, volumeId: String, deviceName: String) async throws

    /// Adds one prepared network device to a QEMU VM. Active domains receive
    /// the device live and in their stored definition; inactive domains update
    /// configuration only.
    func attachNetworkInterface(
        vmId: String, spec: NetworkSpec, attachment: ResolvedNetworkAttachment
    ) async throws

    /// Removes the network device identified by the interface's stable MAC.
    func detachNetworkInterface(vmId: String, spec: NetworkSpec) async throws

    /// Converges a VM's vCPU count and memory size on `spec` (issue #568),
    /// within the headroom the VM was created with. A stopped domain may be
    /// resized in its persistent definition; a backend that cannot unplug a
    /// live vCPU must throw rather than report a config-only write as a
    /// completed online CPU resize.
    /// - Throws: `HypervisorServiceError.notSupported` if this backend cannot
    ///   resize a running VM at all
    func resizeVM(vmId: String, spec: VMSpec) async throws

    /// The same committed reservation together with the exact workload IDs
    /// that produced it, when the backend can provide them atomically. Agent
    /// admission uses membership to keep a manifest orphan reserved when its
    /// daemon-side workload has disappeared.
    func reservationInventory() async -> HypervisorReservationInventory?

    /// A live enumeration that includes unmanaged workloads after restart.
    /// Nil means unknown; cached or process-local inventories cannot certify a fresh host.
    func bootstrapWorkloadIDs() async -> Set<String>?

    /// Re-adopts a VM whose hypervisor process survived an agent restart
    /// (reconciliation phase 2, issue #260): reconnects the control session
    /// and returns the VM's observed status. Backends without a reattachable
    /// session throw `HypervisorServiceError.notSupported`, in which case the
    /// VM stays orphaned.
    func adoptVM(vmId: String, spec: VMSpec) async throws -> VMStatus

    /// Checkpoints a VM (issue #564): guest RAM, device state, and disk
    /// contents captured at one consistent point under `snapshotId`, with the
    /// VM left running.
    /// - Throws: `HypervisorServiceError.notSupported` if this backend has no
    ///   full-VM checkpoint mechanism; `ConvergenceError.unsupported` if a
    ///   writable disk cannot hold one (a raw or Ceph RBD volume, STR-161)
    func checkpointVM(vmId: String, snapshotId: String) async throws -> VMCheckpointReport

    /// Restores a VM in place from one of its checkpoints and resumes it. Same
    /// VM, same identity — it keeps its ID, disks, NICs, and addresses. The
    /// guest's clock is rewound too, and is up to `setGuestClock`.
    /// - Throws: `HypervisorServiceError.notSupported` if this backend cannot
    ///   restore checkpoints
    func restoreVM(vmId: String, snapshotId: String) async throws

    /// Sets a running guest's clock to the current time, if this backend has a way
    /// into the guest.
    func setGuestClock(vmId: String) async -> GuestClockSync.Outcome

    /// Removes a checkpoint's stored state. Idempotent: a checkpoint that is
    /// already gone is a success, so a retried delete converges.
    /// - Throws: `HypervisorServiceError.notSupported` if this backend cannot
    ///   take checkpoints in the first place
    func deleteVMCheckpoint(vmId: String, snapshotId: String) async throws

    /// Whether this backend currently holds a live control session for the VM
    /// — a hypervisor process it can issue hot-plug against (STR-148).
    ///
    /// False for a VM that exists but is powered off, and for an orphan whose
    /// session has not been reattached. The volume reconciler uses it to decide
    /// whether an attachment needs a QMP round trip or is already realized by
    /// having been recorded, since the spawn path rebuilds a VM's disk set from
    /// the recorded volumes.
    ///
    /// Throws when the backend cannot tell (STR-489). False is a promise that
    /// recording is enough, so a lookup that failed must not be read as one:
    /// the volume would report attached and never reach the guest.
    func hasLiveSession(vmId: String) async throws -> Bool

    /// Whether this backend has any guest-observation channel at all.
    ///
    /// A pure short-circuit for the slow-poll loop, which has to establish that
    /// a VM is *running* before probing it — and that costs a status round trip
    /// per VM. Spending one every 30 seconds on a backend that can only answer
    /// nil is waste that scales with the host's VM count, so a backend which
    /// implements neither method below says so once instead.
    ///
    /// `nonisolated` because it is a property of the backend, not of its state:
    /// hopping onto a driver's actor to ask whether it is worth talking to
    /// would queue behind the very work this exists to avoid.
    nonisolated var observesGuests: Bool { get }

    /// Transitions this backend pushes as they happen, or nil for a backend
    /// that can only be polled (STR-135).
    ///
    /// An accelerant, never a source of truth: what arrives here schedules an
    /// observed-state report, and that report re-reads the host exactly as the
    /// periodic one does. So a backend is free to drop events under load, and
    /// the agent is free to coalesce them — the 20-second sync remains the
    /// correctness backstop either way.
    ///
    /// `nonisolated` for the same reason as `observesGuests`: it is a property
    /// of the backend, not of its state, and the agent attaches to it once at
    /// start. Nil rather than an empty stream so "this backend has nothing to
    /// say" is distinguishable at the point the pump is created, and no task is
    /// spawned for a backend that would never yield.
    nonisolated var lifecycleChanges: AsyncStream<VMLifecycleChange>? { get }

    /// Begin pushing into `lifecycleChanges`. Idempotent, and never throws: a
    /// backend that cannot reach its hypervisor right now retries on its own,
    /// because a subscription failing is not a reason to fail agent startup.
    func startObservingLifecycle() async

    /// Stop, releasing whatever the backend registered with its hypervisor and
    /// finishing the stream. Called from `Agent.stop()`, which is the only
    /// scope in which a subscription could otherwise outlive its purpose.
    ///
    /// Scoped to the subscription and nothing else — a backend that wants to
    /// release a connection has `shutdown()` for that, so this stays safe to
    /// call for its stated purpose alone.
    func stopObservingLifecycle() async

    /// Release whatever this backend holds open, because the agent is going
    /// away.
    ///
    /// Separate from `stopObservingLifecycle` because they are different
    /// questions with different scopes: one ends a subscription, this ends the
    /// backend. A driver whose connection is durable — `LibvirtService` holds
    /// one shared RPC connection every call path uses — has no other hook to
    /// close it on, and closing it from the subscription's teardown would make
    /// "stop observing" quietly mean "stop everything".
    func shutdown() async

    /// How long `stopObservingLifecycle` and `shutdown` may take together. All
    /// backends' budgets have to fit into
    /// `AgentLifecycle.shutdownWatchdogSeconds`, with room for the rest of the
    /// agent's teardown.
    nonisolated var shutdownBudgetSeconds: Int { get }

    /// What the guest agent reports about itself — hostname and configured
    /// interfaces (issue #563).
    ///
    /// A backend requirement rather than a concrete driver's method because the
    /// guest-agent channel is a property of the *guest*, not of who launched
    /// it. Reading it through a downcast to one concrete driver made the whole
    /// observation invisible to every other backend.
    ///
    /// Nil is the normal "no usable channel" answer — a VM this backend does
    /// not manage, one with no agent socket, or a guest that did not respond
    /// within its budget — never an error, since nothing converges on it.
    func guestInfo(vmId: String) async -> GuestInfo?

    /// Guest memory usage from the VM's balloon device (issue #567), on the
    /// same terms as `guestInfo`: nil means "no stats", never "no memory used".
    func memoryStats(vmId: String) async -> VMMemoryStats?
}

// MARK: - Default Implementations

public extension HypervisorService {
    public func resourceEnforcementEvidence(
        vmId: String, application: ResourceEnforcementProducer.Application,
        desired: BurstableResourceLimits
    ) async -> WorkloadResourceLimitsEvidence {
        .sample(limits: desired, boundary: nil, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes)
    }

    func resourceLimitsEvidence(vmId: String, desired: BurstableResourceLimits) async -> WorkloadResourceLimitsEvidence
    {
        .sample(limits: desired, boundary: nil, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes)
    }
    func bootstrapWorkloadIDs() async -> Set<String>? { nil }

    func refreshInstanceMetadata(vmId: String, metadata: InstanceMetadata?) async throws {}

    func restoreMetadataInterfaceInventory(vmId: String, interfaces: [String]) async {}

    func reconfigureMetadataInterfaces(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo?,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?
    ) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not require metadata-interface reconfiguration")
    }

    func attachNetworkInterface(
        vmId: String, spec: NetworkSpec, attachment: ResolvedNetworkAttachment
    ) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support VM network hot-plug")
    }

    func detachNetworkInterface(vmId: String, spec: NetworkSpec) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support VM network hot-unplug")
    }

    func setDiskIOLimits(vmId: String, volumeId: String, limits: VolumeIOLimits?) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support per-volume I/O limits")
    }

    func diskBlockPolicy(vmId: String, volumeId: String, requestedMode: VolumeBlockMode)
        async throws -> AppliedBlockDevicePolicy
    {
        throw HypervisorServiceError.notSupported("block policy read-back is not supported")
    }

    func diskIOLimits(vmId: String, volumeId: String) async throws -> VolumeIOLimits {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not report per-volume I/O limits")
    }

    func diskIOCounterSample(vmId: String, volumeId: String) async -> VolumeIOCounterSample? { nil }

    /// Backends must opt in to running resize. The default refuses rather than
    /// implying any online resize support.
    func resizeVM(vmId: String, spec: VMSpec) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support resizing a running VM")
    }

    /// Backends must opt in to orphan re-adoption; without an explicit
    /// implementation an orphan cannot be reattached.
    func adoptVM(vmId: String, spec: VMSpec) async throws -> VMStatus {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support re-adopting orphaned VMs")
    }

    /// Backends that cannot hot-plug report no live session, so the volume
    /// reconciler records the attachment and lets the next boot realize it.
    func hasLiveSession(vmId: String) async -> Bool { false }

    /// Backends opt in to guest observation, and the default agrees with the
    /// two defaults below: a backend that reports nothing is not asked.
    nonisolated var observesGuests: Bool { false }

    /// Backends opt in to pushing lifecycle transitions. Nil is not a
    /// degradation: it is how every backend behaved before STR-135, and the
    /// next full desired-state payload remains the backstop for opted-in
    /// backends too.
    nonisolated var lifecycleChanges: AsyncStream<VMLifecycleChange>? { nil }
    func startObservingLifecycle() async {}
    func stopObservingLifecycle() async {}

    /// Backends whose resources are per-VM rather than per-driver — every one
    /// but `LibvirtService` today — have nothing to release when the agent
    /// exits.
    func shutdown() async {}

    /// Enough to close connections.
    nonisolated var shutdownBudgetSeconds: Int { 5 }

    /// Backends with no guest-agent channel (Firecracker, the mock) report
    /// nothing rather than an error: guest observation is informational, and
    /// nothing keys convergence or scheduling on it.
    func guestInfo(vmId: String) async -> GuestInfo? { nil }

    /// Likewise for balloon statistics, which need a virtio-balloon device the
    /// backend may not attach at all.
    func memoryStats(vmId: String) async -> VMMemoryStats? { nil }

    /// Backends that rebuild a VM from its spec on every spawn (rather than
    /// from a stored configuration) need nothing before a boot: a spawn that
    /// reads the spec has no stored ceiling to widen.
    func redefineVM(vmId: String, spec: VMSpec) async throws {}

    func convergeDiskBootOrder(vmId: String, volumes: [VolumeSpec]) async throws {}

    func convergeCPUType(vmId: String, spec: VMSpec) async throws {}

    func convergeDiskBlockPolicies(vmId: String, volumes: [VolumeSpec]) async throws {}

    func convergeGuestBootstrap(
        vmId: String, spec: VMSpec,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?
    ) async throws {}

    func ensureMemoryCeiling(vmId: String, spec: VMSpec) async throws {}

    /// Backends must opt in to full-VM checkpoints (issue #564). Without an
    /// explicit implementation the control plane's capability gate keeps the
    /// request away in the first place; this default is the belt-and-braces
    /// answer for one that arrives anyway.
    func checkpointVM(vmId: String, snapshotId: String) async throws -> VMCheckpointReport {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support full-VM checkpoints")
    }

    func restoreVM(vmId: String, snapshotId: String) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support restoring full-VM checkpoints")
    }

    func setGuestClock(vmId: String) async -> GuestClockSync.Outcome {
        .notSet("\(hypervisorType.displayName) can't set a guest's clock")
    }

    func deleteVMCheckpoint(vmId: String, snapshotId: String) async throws {
        throw HypervisorServiceError.notSupported(
            "\(hypervisorType.displayName) does not support full-VM checkpoints")
    }

    /// Stops and deletes a VM
    func stopAndDeleteVM(vmId: String) async throws {
        do {
            try await shutdownVM(vmId: vmId)
            // Wait for graceful shutdown
            try await Task.sleep(for: .seconds(2))
        } catch {
            // Continue with deletion even if shutdown fails
        }
        try await deleteVM(vmId: vmId)
    }
}
