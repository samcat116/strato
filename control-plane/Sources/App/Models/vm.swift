import Fluent
import Vapor
import StratoShared

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class VM: Model, @unchecked Sendable {
    @OptionalField(key: "admitted_reservation")
    var admittedReservation: WorkloadAdmittedReservation?

    @OptionalField(key: "resource_class")
    var resourceClass: WorkloadResourceClassSnapshot?

    static let schema = "vms"

    @ID(key: .id)
    var id: UUID?

    // Basic VM metadata
    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var description: String

    @Field(key: "image")
    var image: String

    // VM status and hypervisor tracking
    @ProtocolEnum(key: "status")
    var status: VMStatus

    @OptionalField(key: "hypervisor_id")
    var hypervisorId: String?

    /// How often this guest has changed hosts, starting at 1. Maintained by the
    /// database (`AddGuestCertificateIssuance`): never assign it from Swift, and
    /// read it only from a freshly loaded row. Nil only on a model that was not
    /// read back.
    @OptionalField(key: "placement_generation")
    var placementGeneration: Int64?

    // When `status` last changed. Used by the reconciliation sweep to detect VMs
    // stuck in a transitional state past a timeout.
    @OptionalField(key: "status_changed_at")
    var statusChangedAt: Date?

    // Desired/observed state split (reconciliation phase 2, issue #260).
    // `desiredStatus` is the goal written by API mutations; `status` above is
    // purely observed. `generation` bumps on every desired change and
    // `observedGeneration` records the last generation the owning agent
    // confirmed converging to.
    @ProtocolEnum(key: "desired_status")
    var desiredStatus: DesiredVMStatus

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    // Edge nonces (ADR 0001 stage 9, STR-151). Reboot and restore are the two
    // VM verbs `desiredStatus` cannot express: a reboot starts and ends
    // `.running`, and "be at checkpoint C" stops being true the moment the guest
    // resumes. Counting each request turns both into ordinary desired state —
    // the agent applies one only when the count outranks the one it durably
    // recorded, so a replayed sync converges instead of restarting a guest
    // twice.
    //
    // They are deliberately *separate* from `generation` rather than folded into
    // it. `generation` guards ordering and is idempotent by design: an agent
    // that re-applies it does nothing. An edge is the opposite, so it needs its
    // own counter, applied once, and a durable record on the other side.
    @Field(key: "reboot_generation")
    var rebootGeneration: Int64

    @Field(key: "restore_generation")
    var restoreGeneration: Int64

    /// The checkpoint `restoreGeneration` names. Meaningless while that counter
    /// is zero. Not a foreign key: the checkpoint may be deleted long after the
    /// restore it drove, and a `RESTRICT` would make ordinary cleanup fail on a
    /// VM that was once restored.
    @OptionalField(key: "restore_snapshot_id")
    var restoreSnapshotID: UUID?

    // Convergence progress mirrored from the agent's observed-state report
    // (STR-142). Purely observed and written only by `ObservedStateApplier`:
    // `convergencePhase` is the agent's human-readable current step, non-nil
    // only while it is actively converging toward a newer generation;
    // `lastError` and `failedGeneration` are its most recent convergence
    // failure and the generation that produced it, both cleared by the report
    // that follows a successful convergence. Projected as the API's
    // `conditions` block.
    @OptionalField(key: "convergence_phase")
    var convergencePhase: String?

    @OptionalField(key: "last_error")
    var lastError: String?

    @OptionalField(key: "failed_generation")
    var failedGeneration: Int64?

    /// When the current error/generation pair was first observed. Stable while
    /// identical heartbeats repeat it, and cleared by successful convergence.
    @OptionalField(key: "last_error_at")
    var lastErrorAt: Date?

    /// A control-plane assembly failure is independent of the convergence
    /// progress an agent reports. Keeping it in its own columns prevents a
    /// heartbeat for the VM's last successfully received generation from
    /// clearing the reason while the VM is still omitted from every new sync.
    @OptionalField(key: "desired_state_assembly_error")
    var desiredStateAssemblyError: String?

    @OptionalField(key: "desired_state_assembly_error_generation")
    var desiredStateAssemblyErrorGeneration: Int64?

    @OptionalField(key: "desired_state_assembly_error_at")
    var desiredStateAssemblyErrorAt: Date?

    /// Internal claim for the sustained-divergence warning. Nil starts a new
    /// episode; the sweep atomically stamps it before logging.
    @OptionalField(key: "divergence_detected_at")
    var divergenceDetectedAt: Date?

    /// When the stuck-convergence sweep gives up on the outstanding mutations
    /// and marks this VM degraded (STR-147). Unlike the three fields above this
    /// is written by the *mutation* path, not the report: every accepted
    /// mutation stamps `max(existing, now + budget)`, so a short-budget
    /// mutation cannot shorten a long one's runway. Nil means nothing is
    /// outstanding — cleared on convergence and on failure alike.
    @OptionalField(key: "convergence_deadline")
    var convergenceDeadline: Date?

    /// Outstanding cleanup participants blocking this VM's removal (ADR 0001,
    /// stage 3). Empty for a live VM; stamped when a `DELETE` marks
    /// `desiredStatus = .absent`, and drained a token at a time until the row
    /// is reaped. See `ResourceFinalizer`.
    @Field(key: "finalizers")
    var finalizers: [String]

    /// The VM's DNS label (issue #770) — the leftmost label of the name it
    /// registers under in the primary zone of each network it has a NIC on.
    ///
    /// Stored rather than derived from `name` on read, for two reasons: a
    /// slug is lossy, so renaming a VM would otherwise silently move its
    /// records out from under whatever depends on them; and operators need to
    /// pick a name a slug can't produce. Defaulted from a slugified `name` at
    /// create time. Nil for VMs that predate the column — they get no derived
    /// records until one is set.
    @OptionalField(key: "hostname")
    var hostname: String?

    /// Whether the instance metadata service answers this VM (STR-185) —
    /// Strato's equivalent of EC2's `MetadataOptions.HttpEndpoint`, and the
    /// per-workload lever `LogicalNetwork.metadataEnabled` is too coarse to be.
    ///
    /// An opt-*out*, defaulting true. Off is enforced twice by the VM's agent:
    /// the listener refuses the caller, and the VM's OVN ports join a deny group
    /// whose ACL outranks the non-overridable IMDS allow, so the guest cannot
    /// reach the address at all. The two together are what make it a kill
    /// switch rather than a preference.
    ///
    /// Composes with the network switch as an AND — a VM on a network with
    /// metadata off has no service either way — and neither is derived from the
    /// other, so this column reports what an operator asked of *this VM*.
    ///
    /// Editing it deliberately does **not** bump `generation`, like the
    /// network's: nothing about how the VM is realized changes, and both
    /// enforcement points are level-triggered — the listener re-reads the
    /// document on every push (`MetadataStore` applies at an equal generation
    /// for exactly this class of edit) and membership converges on every sync.
    /// A bump would additionally mean a hardening edit could not be applied to
    /// a VM whose convergence is already failing.
    @Field(key: "metadata_enabled")
    var metadataEnabled: Bool

    /// Native NAT has no link-local metadata transport, including for legacy
    /// rows that predate backend-specific defaults.
    var effectiveMetadataEnabled: Bool { hypervisorType != .appleVirtualization && metadataEnabled }

    /// Where this VM reads first-boot guest configuration (STR-64). The
    /// historical `.iso` shape carries the complete immutable NoCloud seed;
    /// `.imds` keeps only pre-network bootstrap on that ISO and fetches the
    /// remaining documents from the link-local metadata service.
    ///
    /// Fixed at create because the ISO is materialized with the domain. New
    /// x86 QEMU API creates default to `.imds`; ARM64 QEMU and Firecracker
    /// default to `.iso`. The schema migration and this model's low-level
    /// initializer retain `.iso` so upgrades and fixture construction never
    /// move an existing VM implicitly.
    @ProtocolEnum(key: "metadata_source")
    var metadataSource: MetadataSource

    /// Secret capability used only by an IMDS-backed NoCloud seed's URL.
    /// It is stable for the VM's lifetime because a running guest keeps the
    /// seed it booted with, and it is not part of any public VM response.
    @Field(key: "metadata_seed_token")
    var metadataSeedToken: UUID

    // Observed guest-agent (qga) state (issue #563). Purely informational and
    // best-effort: nil until the agent's guest-info poll first sees a
    // responsive qga on this VM. `qgaAvailable` records the positive liveness
    // signal; `observedHostname` is the guest OS's own hostname.
    @OptionalField(key: "qga_available")
    var qgaAvailable: Bool?

    @OptionalField(key: "guest_agent_observation")
    var guestAgentObservation: GuestAgentObservation?

    /// What the VM's host last knew of the identity daemon (STR-172).
    @OptionalField(key: "guest_identity_observation")
    var guestIdentityObservation: GuestIdentityObservation?

    @OptionalField(key: "observed_hostname")
    var observedHostname: String?

    // Observed guest memory usage from the VM's virtio-balloon device
    // (issue #567). Purely informational, populated by the agent's balloon
    // stats poll; nil for guests without the virtio_balloon driver. Total is
    // the memory the guest OS actually sees (less than the grant: firmware
    // reservations and balloon inflation come out of it); available is what
    // the guest can allocate without swapping. `guestMemoryStatsAt` stamps
    // the last report so readers can judge freshness.
    @OptionalField(key: "guest_memory_total_bytes")
    var guestMemoryTotalBytes: Int64?

    @OptionalField(key: "guest_memory_available_bytes")
    var guestMemoryAvailableBytes: Int64?

    @OptionalField(key: "guest_memory_stats_at")
    var guestMemoryStatsAt: Date?

    // Observed balloon size — `query-balloon`'s `actual`, the memory the
    // balloon currently leaves the guest (issue #567 phase 2). Unlike the two
    // above this comes from QEMU rather than the guest driver, and it is what
    // says whether a `balloonTarget` was actually reached: it converges toward
    // the target as the guest hands pages back.
    @OptionalField(key: "guest_memory_balloon_actual_bytes")
    var guestMemoryBalloonActualBytes: Int64?

    /// Latest host-side cgroup/guest contention sample (STR-266). Balloon
    /// values remain in their established fields above and are exported next
    /// to this snapshot; they are not duplicated here.
    @OptionalField(key: "resource_telemetry")
    var resourceTelemetry: WorkloadResourceTelemetry?

    @OptionalField(key: "resource_telemetry_received_at")
    var resourceTelemetryReceivedAt: Date?

    /// Operator-requested memory ceiling for the running guest, in bytes
    /// (issue #567 phase 2). Nil — the default — means no ballooning: the
    /// guest keeps its whole `memory` grant. Setting it inflates the VM's
    /// virtio-balloon so the host can reclaim the difference; it deliberately
    /// does *not* change `memory`, so the quota charge and the scheduler's
    /// reservation stay at what was committed. Always at most `memory`.
    @OptionalField(key: "balloon_target")
    var balloonTarget: Int64?

    @ProtocolEnum(key: "hypervisor_type")
    var hypervisorType: HypervisorType

    // Project and environment tracking
    @Parent(key: "project_id")
    var project: Project

    @Field(key: "environment")
    var environment: String

    /// See `LabeledResource`. Policies can decide access by these. Not published
    /// to the guest.
    @Field(key: "labels")
    var labels: [String: String]

    /// Free-form notes published to the guest as its instance tags (STR-66).
    /// Ordinary metadata only: neither the control plane nor the guest may
    /// treat an annotation as an authorization claim.
    @Field(key: "annotations")
    var annotations: [String: String]

    // Optional reference to the Image used to create this VM (new image system)
    @OptionalParent(key: "image_id")
    var sourceImage: Image?

    // Managed boot and data volumes attached to this VM. Requires eager loading.
    @Children(for: \.$vm)
    var volumes: [Volume]

    // Network interfaces attached to this VM (requires eager loading with .with(\.$networkInterfaces))
    @Children(for: \.$vm)
    var networkInterfaces: [VMNetworkInterface]

    // CPU configuration
    @Field(key: "cpu")
    var cpu: Int  // boot_vcpus

    @Field(key: "max_cpu")
    var maxCpu: Int  // max_vcpus

    // Memory configuration (in bytes)
    @Field(key: "memory")
    var memory: Int64

    /// Upper bound for online memory growth (issue #568), the counterpart of
    /// `maxCpu`. Fixed when the VM's hypervisor process spawns, so raising
    /// `memory` past it needs a stop/start; equal to `memory` for VMs created
    /// without headroom, which get no hot-pluggable memory device at all.
    @Field(key: "max_memory")
    var maxMemory: Int64

    @Field(key: "hugepages")
    var hugepages: Bool

    @Field(key: "shared_memory")
    var sharedMemory: Bool

    // Disk configuration
    @Field(key: "disk")
    var disk: Int64

    // Payload configuration (kernel, initramfs, etc.)
    @OptionalField(key: "kernel_path")
    var kernelPath: String?

    @OptionalField(key: "initramfs_path")
    var initramfsPath: String?

    @OptionalField(key: "cmdline")
    var cmdline: String?

    // Legacy create-time SSH key. Kept during the plural authorized-key
    // transition so an older control-plane replica can still read the first
    // key written by STR-66. New assembly uses `effectiveSSHAuthorizedKeys`.
    @OptionalField(key: "ssh_public_key")
    var sshPublicKey: String?

    /// The authoritative keys published in `InstanceMetadata` and carried in
    /// `VMSpec` (STR-66). Empty is a real value: it revokes every key from the
    /// metadata document, even though applying that revocation inside an
    /// already-running guest remains cloud-init's responsibility.
    @Field(key: "ssh_authorized_keys")
    var sshAuthorizedKeys: [String]

    // Caller-supplied cloud-init user data (any format cloud-init dispatches
    // on: #cloud-config, #! scripts, #include, MIME multipart, ...), stored
    // verbatim and passed to the agent in the VM spec.
    @OptionalField(key: "user_data")
    var userData: String?

    @OptionalField(key: "firmware_path")
    var firmwarePath: String?

    // Machine profile (issue #565): what Windows 11 / Server 2025 need beyond
    // resource sizing. The control plane records the intent only — the agent
    // realizes it by selecting the signed EDK2 firmware set and running a
    // per-VM swtpm. Both default false, which is pre-#565 behavior.
    @Field(key: "secure_boot")
    var secureBoot: Bool

    @Field(key: "tpm_enabled")
    var tpmEnabled: Bool

    /// Whether Strato's root guest daemon is expected in this VM. Fixed at
    /// creation because changing it changes the domain's PCI device topology.
    @Field(key: "guest_agent_enabled")
    var guestAgentEnabled: Bool

    /// Whether Strato's identity daemon is installed at first boot (STR-172).
    /// Fixed at creation for the same reason. It does not decide whether the VM
    /// may have a certificate; that belongs to its workload registration.
    @Field(key: "guest_identity_enabled")
    var guestIdentityEnabled: Bool

    /// The CPU the guest sees (STR-413). Changes only while the VM is stopped,
    /// because a guest can't get another CPU while it runs.
    @Field(key: "cpu_type")
    var cpuType: VMCPUType

    /// Root-level guest intent; returned only by the deliberately privileged config endpoint.
    @OptionalField(key: "guest_config")
    private var storedGuestConfig: StoredGuestConfig?

    var guestConfig: GuestConfig? {
        get { storedGuestConfig?.value }
        set { storedGuestConfig = newValue.map(StoredGuestConfig.init) }
    }

    @OptionalField(key: "guest_config_evidence")
    var guestConfigEvidence: StoredGuestConfigEvidence?

    /// A guest-channel failure can be terminal before any read-back exists.
    /// Keep that generation across restart without inventing observed facts.
    @OptionalField(key: "guest_config_failed_generation")
    var guestConfigFailedGeneration: Int64?

    /// Actual VM generation that first realized the latest guest request.
    @OptionalField(key: "guest_config_realized_generation")
    var guestConfigRealizedGeneration: Int64?

    // Graphics console (issue #566): whether the guest boots with a display
    // device and a VNC server for the web UI to attach to. Like the machine
    // profile above, the control plane records only the intent — the agent
    // picks the display device and owns the socket.
    //
    // Fixed at create, because the display device lives in the QEMU process's
    // argument vector: a VM cannot gain or lose a display without being
    // recreated, and a stop/start respawns from the arguments it was created
    // with.
    @Field(key: "graphics_console")
    var graphicsConsole: Bool

    // Console configuration
    @Enum(key: "console_mode")
    var consoleMode: ConsoleMode

    @Enum(key: "serial_mode")
    var serialMode: ConsoleMode

    // Timestamps
    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String,
        image: String,
        projectID: UUID,
        environment: String,
        cpu: Int,
        memory: Int64,
        disk: Int64,
        status: VMStatus = .created,
        hypervisorType: HypervisorType = .qemu,
        maxCpu: Int? = nil,
        maxMemory: Int64? = nil,
        hugepages: Bool = false,
        sharedMemory: Bool = false,
        consoleMode: ConsoleMode = .pty,
        serialMode: ConsoleMode = .pty,
        secureBoot: Bool = false,
        tpmEnabled: Bool = false,
        guestAgentEnabled: Bool = false,
        guestIdentityEnabled: Bool = false,
        cpuType: VMCPUType = .host,
        graphicsConsole: Bool = false,
        metadataEnabled: Bool = true,
        metadataSource: MetadataSource = .iso,
        metadataSeedToken: UUID = UUID()
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.image = image
        self.$project.id = projectID
        self.environment = environment
        self.labels = [:]
        self.annotations = [:]
        self.cpu = cpu
        self.maxCpu = maxCpu ?? cpu
        self.memory = memory
        self.maxMemory = max(maxMemory ?? memory, memory)
        self.disk = disk
        self.status = status
        self.desiredStatus = .shutdown
        self.generation = 0
        self.observedGeneration = 0
        self.rebootGeneration = 0
        self.restoreGeneration = 0
        self.finalizers = []
        self.hypervisorType = hypervisorType
        self.hugepages = hugepages
        self.sharedMemory = sharedMemory
        self.consoleMode = consoleMode
        self.serialMode = serialMode
        self.secureBoot = secureBoot
        self.tpmEnabled = tpmEnabled
        self.guestAgentEnabled = guestAgentEnabled
        self.guestIdentityEnabled = guestIdentityEnabled
        self.cpuType = cpuType
        self.graphicsConsole = graphicsConsole
        self.metadataEnabled = hypervisorType == .appleVirtualization ? false : metadataEnabled
        self.metadataSource = metadataSource
        self.metadataSeedToken = metadataSeedToken
        self.sshAuthorizedKeys = []
    }
}

extension VM: Content {}

// MARK: - Computed Properties

extension VM {
    /// Plural STR-66 storage, with a compatibility fallback for a row created
    /// by an older replica before the backfill or during a rolling deployment.
    var effectiveSSHAuthorizedKeys: [String] {
        sshAuthorizedKeys.isEmpty ? sshPublicKey.map { [$0] } ?? [] : sshAuthorizedKeys
    }

    /// Writes both the authoritative plural field and the legacy first-key
    /// projection. Keeping the latter in step makes a rollback lose at most the
    /// additional keys rather than all SSH access.
    func setSSHAuthorizedKeys(_ keys: [String]) {
        sshAuthorizedKeys = keys
        sshPublicKey = keys.first
    }

    var isRunning: Bool {
        return status == .running
    }

    var canStart: Bool {
        // `.error` is included so an operator can recover a VM whose state could not
        // be confirmed (e.g. a lost or timed-out start).
        return status == .created || status == .shutdown || status == .error
    }

    var canStop: Bool {
        return status == .running || status == .paused
    }

    /// Updates the VM status, starts a fresh divergence episode, and stamps the
    /// change time for reconciliation sweeps. Does not persist — call
    /// `save(on:)` afterwards.
    func setStatus(_ newStatus: VMStatus, at instant: ClusterInstant) {
        status = newStatus
        statusChangedAt = instant.date
        divergenceDetectedAt = nil
    }

    /// Records a new desired state in memory. The caller advances the
    /// generation through `DesiredStateGenerationWriter` in the same
    /// transaction that persists it.
    func setDesiredStatus(_ newDesired: DesiredVMStatus) {
        desiredStatus = newDesired
    }

    /// Asks the owning agent to restart this VM once (ADR 0001 stage 9,
    /// STR-151): bumps the reboot nonce. `ResourceMutation` advances the
    /// ordinary generation alongside it before persisting.
    ///
    /// Both counters move because they answer different questions. The nonce is
    /// what the *agent* diffs against its durable record to decide whether to
    /// act; `generation` is what the *control plane* diffs to decide whether the
    /// mutation has converged, and it is what carries the reboot into the
    /// conditions block, the stuck-convergence sweep and the webhook without a
    /// single branch of its own.
    ///
    /// The desired status is deliberately untouched: a reboot starts and ends
    /// `.running`, which is exactly why it needed a nonce in the first place.
    func requestReboot() {
        rebootGeneration += 1
    }

    /// Asks the owning agent to load `snapshotID` back into this VM once
    /// (STR-151). Sets the desired status to `.running` alongside the nonce —
    /// the restored guest resumes, so desired state has to agree or the next
    /// sync would stop it right back. `ResourceMutation` advances `generation`.
    func requestRestore(snapshotID: UUID) {
        restoreGeneration += 1
        restoreSnapshotID = snapshotID
        setDesiredStatus(.running)
    }

    /// Realigns desired state with observed reality after a failed operation.
    /// The convergence writer advances the generation when this returns true.
    /// Without this, the unachieved intent lingers —
    /// e.g. a failed boot leaves `desired_status = .running`, which a later
    /// sync would replay without any new user action.
    ///
    /// A deletion's `.absent` is the one intent never abandoned (issue #734).
    /// Replaying it is idempotent and converges on what the user already
    /// committed to; reverting it to a live resting state resurrects a VM the
    /// user deleted — and once the agent has torn the VM down, the reconciler
    /// sees a live desired state for a VM it does not have and creates a fresh
    /// blank one in its place. A stuck delete keeps converging toward absent.
    ///
    /// Returns whether anything changed; does not persist.
    @discardableResult
    func revertDesiredToObserved() -> Bool {
        guard desiredStatus != .absent else { return false }

        let resting: DesiredVMStatus
        switch status {
        case .running, .starting:
            resting = .running
        case .paused:
            resting = .paused
        case .created, .shutdown, .stopping, .error, .unknown:
            resting = .shutdown
        case .unspecified, .UNRECOGNIZED:
            return false
        }
        guard desiredStatus != resting else { return false }
        setDesiredStatus(resting)
        return true
    }

    /// Resolves the in-flight state a failed mutation left on this VM
    /// (issue #259/#412): a still-transitional VM — or one whose `create` never
    /// settled (`.created`) — is escalated to `.error`, then desired state is
    /// realigned with observed reality (`revertDesiredToObserved`) so the
    /// unachieved intent does not linger and replay on a later sync. A stuck
    /// *delete* is exempt from that realignment — see
    /// `revertDesiredToObserved` — so a timed-out delete cannot resurrect the
    /// VM. Shared by reported-failure handling and the stuck-convergence sweep.
    /// Returns whether desired state changed and needs a new generation; a
    /// status-only escalation does not. Does not persist, so it doesn't count
    /// the error either: the caller does, once the write went through.
    ///
    /// Takes the mutation kind rather than an operation row: lifecycle
    /// mutations no longer write one (STR-147), and `.create` is the only thing
    /// this ever read off it.
    @discardableResult
    func resolveForStuckOperation(
        mutation: VMOperationKind, at instant: ClusterInstant
    ) -> Bool {
        if status.isTransitional || (mutation == .create && status == .created) {
            setStatus(.error, at: instant)
        }
        return revertDesiredToObserved()
    }

    var isInError: Bool { status == .error }

    var canPause: Bool {
        return status == .running
    }

    var canResume: Bool {
        return status == .paused
    }
}

// MARK: - Response DTO

struct InterfaceAddressResponse: Content {
    let family: String
    let address: String
    let prefixLength: Int
    let gateway: String?

    /// Generic over `InterfaceAddressRow` so the sandbox NIC response reuses
    /// this DTO rather than growing a field-identical twin (STR-102).
    init(from address: some InterfaceAddressRow) {
        self.family = address.family
        self.address = address.address
        self.prefixLength = address.prefixLength
        self.gateway = address.gateway
    }
}

/// One address the guest actually configured on a NIC, as reported by the QEMU
/// guest agent (issue #563). Distinct from `InterfaceAddressResponse` (the
/// allocated address): no gateway, and `prefixLength` is optional since qga
/// does not always supply one.
struct ObservedInterfaceAddressResponse: Content {
    let family: String
    let address: String
    let prefixLength: Int?

    init(from address: VMInterfaceObservedAddress) {
        self.family = address.family
        self.address = address.address
        self.prefixLength = address.prefixLength
    }
}

enum NetworkInterfaceAttachmentState: String, Content {
    case attaching
    case attached
    case detaching
    case attachFailed = "attach_failed"
    case detachFailed = "detach_failed"
}

struct NetworkInterfaceResponse: Content {
    let id: UUID?
    /// The network this NIC attaches to. The id is the reference; the name is a
    /// display label, present only when the caller eager-loaded the relation
    /// (issue #765).
    let networkId: UUID
    let network: String?
    let macAddress: String
    let addresses: [InterfaceAddressResponse]
    /// Guest-reported addresses (issue #563), distinct from the allocated
    /// `addresses`. Empty until a guest agent reports them.
    let observedAddresses: [ObservedInterfaceAddressResponse]
    let mtu: Int?
    let deviceName: String
    let orderIndex: Int
    /// The security groups filtering this NIC (STR-34), sorted to match the
    /// order agents receive in the spec. Deliberately **nil when the relation
    /// wasn't eager-loaded**, unlike the `.value ?? []` treatment of the
    /// address lists: an empty array here reads as "this NIC is in no group",
    /// a security claim a forgotten `.with(...)` must not be able to make.
    let securityGroupIds: [UUID]?
    let securityGroupStatus: String?
    let securityGroupLastError: String?
    let securityGroupLastErrorAt: Date?
    let attachmentState: NetworkInterfaceAttachmentState
    let attachmentError: String?

    init(from nic: VMNetworkInterface, vm: VM) {
        self.id = nic.id
        self.networkId = nic.$logicalNetwork.id
        self.network = nic.$logicalNetwork.value?.name
        self.macAddress = nic.macAddress
        // ipv4-first for a stable, familiar ordering.
        self.addresses = (nic.$addresses.value ?? [])
            .sorted { ($0.family, $0.address) < ($1.family, $1.address) }
            .map(InterfaceAddressResponse.init)
        // `.value ?? []` tolerates callers that didn't eager-load the children.
        self.observedAddresses = (nic.$observedAddresses.value ?? [])
            .sorted { ($0.family, $0.address) < ($1.family, $1.address) }
            .map(ObservedInterfaceAddressResponse.init)
        self.mtu = nic.mtu
        self.deviceName = nic.deviceName
        self.orderIndex = nic.orderIndex
        self.securityGroupIds = nic.$securityGroupMemberships.value.map { memberships in
            memberships.map { $0.$securityGroup.id }.sorted { $0.uuidString < $1.uuidString }
        }
        self.securityGroupStatus = nic.securityGroupStatus
        self.securityGroupLastError = nic.securityGroupLastError
        self.securityGroupLastErrorAt = nic.securityGroupLastErrorAt
        if let detachGeneration = nic.detachGeneration {
            if vm.failedGeneration == detachGeneration {
                self.attachmentState = .detachFailed
                self.attachmentError = vm.lastError
            } else {
                self.attachmentState = .detaching
                self.attachmentError = nil
            }
        } else if let attachGeneration = nic.attachGeneration,
            vm.observedGeneration < attachGeneration
        {
            if vm.failedGeneration == attachGeneration {
                self.attachmentState = .attachFailed
                self.attachmentError = vm.lastError
            } else {
                self.attachmentState = .attaching
                self.attachmentError = nil
            }
        } else {
            self.attachmentState = .attached
            self.attachmentError = nil
        }
    }
}

enum InstanceIdentityStatus: String, Content, Sendable {
    case enabled
    case revoked
}

struct VMDetailResponse: Content {
    let admittedReservation: WorkloadAdmittedReservation?
    let effectiveMemoryReservationBytes: Int64?
    let resourceClass: WorkloadResourceClassSnapshot?
    let resourceClassKind: WorkloadResourceClassKind
    let id: UUID?
    let name: String
    let description: String
    let image: String
    let imageId: UUID?
    let projectId: UUID?
    /// Which of the project's environments the VM is charged to. Volumes attach
    /// only within the same one.
    let environment: String
    let status: VMStatus
    let hypervisorType: HypervisorType
    let hypervisorId: String?
    let cpu: Int
    let maxCpu: Int
    let memory: Int64
    let memoryFormatted: String
    /// Ceiling for online memory growth (issue #568); equal to `memory` when
    /// the VM was created without hot-add headroom.
    let maxMemory: Int64
    let disk: Int64
    let diskFormatted: String
    let networkInterfaces: [NetworkInterfaceResponse]
    /// The VM's DNS label (issue #770) — what it registers as in the primary
    /// zone of each network it sits on. Distinct from `observedHostname`,
    /// which is whatever the guest OS calls itself.
    let hostname: String?
    /// Machine profile (issue #565): whether the guest boots with UEFI Secure
    /// Boot and whether it has an emulated TPM 2.0.
    let secureBoot: Bool
    let tpmEnabled: Bool
    /// Whether this VM was created with Strato's vsock guest-agent channel.
    let guestAgentEnabled: Bool
    /// Whether this VM was created with Strato's identity daemon (STR-172).
    let guestIdentityEnabled: Bool
    /// The CPU the guest sees (STR-413): `host`, a portable level or a QEMU model.
    let cpuType: VMCPUType
    /// Graphics console (issue #566): whether the guest has a display device
    /// whose framebuffer the web UI can attach to. Fixed at create.
    let graphicsConsole: Bool
    /// Whether the instance metadata service answers this VM (STR-185).
    /// Editable, unlike the two above — hardening an existing workload is the
    /// case it was added for. This is the VM's own switch: a VM on a network
    /// with `metadataEnabled` off still reports `true` here if nobody asked for
    /// it to be off, because that is what an operator set and what turning the
    /// network's switch back on would restore. Backends without a metadata
    /// transport, including Apple NAT, always report false.
    let metadataEnabled: Bool
    /// Guest-bootstrap source selected when the VM was created (STR-64).
    let metadataSource: MetadataSource
    /// For access decisions, and not visible to the guest (STR-465).
    let labels: [String: String]
    /// Mutable, guest-visible instance metadata (STR-66). Ordinary operator
    /// notes, never identity or authorization input.
    let annotations: [String: String]
    /// The former name of `annotations`, for clients from before STR-465.
    let tags: [String: String]
    let sshAuthorizedKeys: [String]
    /// Observed guest-agent view (issue #563). `qgaAvailable` is nil until the
    /// agent's slow poll first sees a responsive qga; `observedHostname` is the
    /// guest OS's own hostname when it reported one.
    let qgaAvailable: Bool?
    let guestAgentObservation: GuestAgentObservation?
    /// What the VM's host last knew of the identity daemon.
    let guestIdentityObservation: GuestIdentityObservation?
    let observedHostname: String?
    /// Observed guest memory usage from the virtio-balloon device (issue
    /// #567), nil until a guest with the virtio_balloon driver reports.
    /// `guestMemoryUsedBytes` is derived (`total - available`) — the number
    /// the "committed vs used" UI actually wants.
    let guestMemoryTotalBytes: Int64?
    let guestMemoryAvailableBytes: Int64?
    let guestMemoryUsedBytes: Int64?
    let guestMemoryUsedFormatted: String?
    let guestMemoryStatsAt: Date?
    /// Balloon target (issue #567 phase 2): `balloonTarget` is what an
    /// operator asked the guest to be held to, `guestMemoryBalloonActualBytes`
    /// is what the balloon has actually reached. Both nil on a VM with no
    /// target set; while a target is being applied the actual sits above it.
    let balloonTarget: Int64?
    let balloonTargetFormatted: String?
    let guestMemoryBalloonActualBytes: Int64?
    /// Latest cgroup pressure, memory-event, CPU throttling, and guest-steal
    /// snapshot. Each signal distinguishes unavailable from measured zero.
    let resourceTelemetry: WorkloadResourceTelemetry?
    let resourceTelemetryReceivedAt: Date?
    /// Whether this VM's attached security groups are actually being enforced
    /// (STR-34). False means a realizing agent — the host, or its site's
    /// network controller — registered with a protocol older than the
    /// security-group version, so it decodes the sync and ignores the fields:
    /// the API would otherwise show filtering that no ACL applies. Nil means
    /// the VM is unplaced, so there is no realizer to judge yet. Computed by
    /// `SecurityGroupService.enforcementByVM` from the same realizer lookup
    /// that gates attach/detach, so the two can never disagree.
    let securityGroupsEnforced: Bool?
    /// The VM's SPIFFE instance identity (STR-55) —
    /// `spiffe://<trust-domain>/vm/<vm-id>`, the key its workload registration
    /// is filed under. A *name*, never an authorization: what the identity may
    /// do comes from role bindings against that principal. Nil when the caller
    /// did not resolve it, and when an administrator revoked the registration.
    let spiffeId: String?
    /// The SPIFFE ID in the VM's X.509 certificates, which its organization's
    /// own trust domain signs (STR-167). Nil while certificates are off.
    let certificateSpiffeId: String?
    /// The workload-registration row id, which is also the IAM principal id
    /// role bindings name. Nil together with `spiffeId` after revocation.
    let instanceIdentityPrincipalId: UUID?
    /// Whether the registration was present when the response was assembled.
    /// Nil only when a caller constructs the DTO without resolving identity;
    /// older control planes omit the field and clients must treat that as
    /// unknown rather than revocation.
    let instanceIdentityStatus: InstanceIdentityStatus?
    /// How far the VM is from the state the API was last asked to put it in
    /// (STR-142), derived from the generation pair and the agent's reported
    /// convergence progress. A client can refetch the VM until
    /// `conditions.converged` instead of polling the operation a mutation
    /// returned.
    let conditions: ResourceConditions
    let createdAt: Date?
    let updatedAt: Date?

    init(
        from vm: VM,
        securityGroupsEnforced: Bool? = nil,
        spiffeId: String? = nil,
        certificateSpiffeId: String? = nil,
        instanceIdentityPrincipalId: UUID? = nil,
        instanceIdentityStatus: InstanceIdentityStatus? = nil
    ) {
        self.id = vm.id
        self.admittedReservation = vm.admittedReservation
        self.effectiveMemoryReservationBytes = vm.admittedReservation?.effectiveMemoryBytes
        self.resourceClass = vm.resourceClass
        self.resourceClassKind = vm.resourceClass?.policy.kind ?? .guaranteed
        self.name = vm.name
        self.description = vm.description
        self.image = vm.image
        self.imageId = vm.$sourceImage.id
        self.projectId = vm.$project.id
        self.environment = vm.environment
        self.status = vm.status
        self.hypervisorType = vm.hypervisorType
        self.hypervisorId = vm.hypervisorId
        self.cpu = vm.cpu
        self.maxCpu = vm.maxCpu
        self.memory = vm.memory
        self.memoryFormatted = vm.memory.formattedByteSize
        self.maxMemory = vm.maxMemory
        self.disk = vm.disk
        self.diskFormatted = vm.disk.formattedByteSize
        // `.value ?? []` tolerates callers that didn't eager-load the children;
        // sorted to match the deterministic ordering agents receive in the spec.
        self.networkInterfaces = (vm.$networkInterfaces.value ?? [])
            .inDeviceOrder
            .map { NetworkInterfaceResponse(from: $0, vm: vm) }
        self.securityGroupsEnforced = securityGroupsEnforced
        self.spiffeId = spiffeId
        self.certificateSpiffeId = certificateSpiffeId
        self.instanceIdentityPrincipalId = instanceIdentityPrincipalId
        self.instanceIdentityStatus = instanceIdentityStatus
        self.hostname = vm.hostname
        self.secureBoot = vm.secureBoot
        self.tpmEnabled = vm.tpmEnabled
        self.guestAgentEnabled = vm.guestAgentEnabled
        self.guestIdentityEnabled = vm.guestIdentityEnabled
        self.cpuType = vm.cpuType
        self.graphicsConsole = vm.graphicsConsole
        self.metadataEnabled = vm.effectiveMetadataEnabled
        self.metadataSource = vm.metadataSource
        self.labels = vm.labels
        self.annotations = vm.annotations
        self.tags = vm.annotations
        self.sshAuthorizedKeys = vm.effectiveSSHAuthorizedKeys
        self.qgaAvailable = vm.qgaAvailable
        self.guestAgentObservation = vm.isRunning && vm.guestAgentEnabled ? vm.guestAgentObservation : nil
        self.guestIdentityObservation =
            vm.isRunning && vm.guestIdentityEnabled ? vm.guestIdentityObservation : nil
        self.observedHostname = vm.observedHostname
        self.guestMemoryTotalBytes = vm.guestMemoryTotalBytes
        self.guestMemoryAvailableBytes = vm.guestMemoryAvailableBytes
        if let total = vm.guestMemoryTotalBytes, let available = vm.guestMemoryAvailableBytes {
            let used = max(0, total - available)
            self.guestMemoryUsedBytes = used
            self.guestMemoryUsedFormatted = used.formattedByteSize
        } else {
            self.guestMemoryUsedBytes = nil
            self.guestMemoryUsedFormatted = nil
        }
        self.guestMemoryStatsAt = vm.guestMemoryStatsAt
        self.balloonTarget = vm.balloonTarget
        self.balloonTargetFormatted = vm.balloonTarget?.formattedByteSize
        self.guestMemoryBalloonActualBytes = vm.guestMemoryBalloonActualBytes
        self.resourceTelemetry = vm.resourceTelemetry
        self.resourceTelemetryReceivedAt = vm.resourceTelemetryReceivedAt
        self.conditions = vm.conditions
        self.createdAt = vm.createdAt
        self.updatedAt = vm.updatedAt
    }
}
