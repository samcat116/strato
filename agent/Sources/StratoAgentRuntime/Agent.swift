import Foundation
import Synchronization
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import StratoShared
import StratoAgentCore
import StratoAgentSPIFFE

#if os(Linux)
// One shared Firecracker client backs both VMs and sandboxes (issue #421).
import SwiftFirecracker
// geteuid(): the jailer needs root, so the start-time jailer resolution
// (issue #425) checks the effective uid.
import Glibc
#endif

enum AgentError: Error, LocalizedError {
    case registrationTimeout
    /// The control plane explicitly rejected our identity — retrying with the
    /// same SVID can never succeed.
    case registrationRejected(String)
    /// Registration failed for an unclassified (potentially transient) reason,
    /// e.g. a control-plane database blip — safe to retry with backoff.
    case registrationFailed(String)
    /// A newer registration attempt replaced this one before it resolved (e.g. a
    /// reconnect fired while an earlier attempt was still parked). Fails the stale
    /// attempt so it doesn't leak its awaiter.
    case registrationSuperseded
    case spiffeConfigurationError(String)

    var errorDescription: String? {
        switch self {
        case .registrationTimeout:
            return "Registration timed out waiting for control plane response"
        case .registrationRejected(let reason):
            return "Registration rejected by control plane: \(reason)"
        case .registrationFailed(let reason):
            return "Registration failed (control plane error): \(reason)"
        case .registrationSuperseded:
            return "Registration attempt was superseded by a newer attempt"
        case .spiffeConfigurationError(let message):
            return "SPIFFE configuration error: \(message)"
        }
    }
}

actor Agent {
    struct GuestExecSessionRoute: Sendable {
        let resourceKind: GuestResourceKind
        let sessionKind: GuestExecSessionKind
    }

    let initialAgentID: String  // ID used for registration (hostname or CLI arg)
    var assignedAgentID: String?  // UUID assigned by control plane after registration
    // The URL to dial. It carries no credential — the agent authenticates with
    // its SPIFFE X.509 SVID over mTLS — only the agent's `name`.
    let webSocketURL: String
    let logger: Logger
    let configuration: AgentRuntimeConfiguration

    /// The HTTP(S) base of the control plane, derived from the dialed
    /// WebSocket URL: query off first (the `name` parameter would otherwise
    /// trail every request), scheme swapped to HTTP, `/agent/ws` suffix
    /// dropped. Relative image-download paths resolve against this base and
    /// are fetched over SVID mTLS (issue #493) — the same Envoy listener that
    /// carries the WebSocket.
    var controlPlaneHTTPBase: String {
        WebSocketURLs.httpBase(of: webSocketURL)
    }

    var websocketClient: WebSocketClient?
    // Registry of hypervisor drivers keyed by backend type, populated once in
    // start(). This registry and `getHypervisorService(for:)` are the only
    // places message handling may reach the concrete services — everything
    // else goes through the `HypervisorService` protocol, so adding a backend
    // means one new registration here (plus the enum case and its data tables
    // in HypervisorTypes.swift), not new switch sites.
    var hypervisorServices: [HypervisorType: any HypervisorService] = [:]
    var networkService: (any NetworkServiceProtocol)?
    var imageCacheService: ImageCacheService?
    var storageBackend: (any StorageBackend)?
    var storageBackends: StorageBackendRegistry?
    var consoleSocketManager: ConsoleSocketManager?
    /// The background loops, which the process's `ServiceGroup` runs and stops
    /// (see `AgentLifecycle`).
    nonisolated let loops: AgentBackgroundLoops
    var reconnectState = ControlPlaneReconnectState()
    var interactiveSessionFence = ControlPlaneInteractiveSessionFence()
    var isRunning = false
    // Retain through shutdown and startup failures, until the process exits (or
    // this Agent is destroyed). A stopping loop is waited for only briefly, so
    // releasing ownership in stop() would let a successor race lingering work.
    var stateDirectoryLock: AgentStateDirectoryLock?
    // Set once a shutdown has been requested: by stop(), or by a terminal
    // failure through signalShutdown().
    var shutdownRequested = false
    var stopStarted = false
    var stopFinished = false
    // Resumed by stop() to unblock start(), which parks here for the agent's
    // lifetime instead of busy-sleeping.
    var shutdownContinuation: CheckedContinuation<Void, Never>?
    /// Shuts down the group that runs this agent, which stops the loops before
    /// it stops the agent. Nil when no group does, as in a test.
    var shutdownTrigger: (@Sendable () async -> Void)?
    var registrationContinuation: CheckedContinuation<String, Error>?
    // Bound to `registrationContinuation`: cancelled the moment the continuation
    // is resolved so a resolved registration never leaves a 30s timer dangling.
    var registrationTimeoutTask: Task<Void, Never>?
    // Incremented per registration attempt so a timeout fired by a superseded
    // attempt can be told apart from — and can't fail — the current one.
    var registrationGeneration: UInt64 = 0
    let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)

    // Ordered inbound-message pipeline. The WebSocket client yields decoded frames into
    // `inboundContinuation` in arrival order; one consumer drains the stream and
    // routes each frame onto a per-resource serial lane in `messageQueue`, so operations on
    // the same VM/volume are applied in the order the control plane sent them (issue #179).
    // The consumer runs on `loops.inboundMessages`.
    nonisolated let inboundMessages: AsyncStream<ControlPlaneInboundFrame>
    nonisolated let inboundContinuation: AsyncStream<ControlPlaneInboundFrame>.Continuation
    let messageQueue = SerialTaskQueue()
    var messageConsumerStarted = false

    // Reconciliation phase 2 (issue #260): converges hypervisor reality toward
    // the control plane's desired-state syncs. Work items run on per-VM serial
    // lanes, so two items can never interleave operations on one VM.
    var reconciler: Reconciler?
    /// Live migrations to and from this host (STR-13). Nil where no workload
    /// could be part of one.
    var liveMigrations: LiveMigrationCoordinator?
    /// Latest result of the network-fabric pass. It is replaced atomically for
    /// each desired-state message and included in every later observed report,
    /// so a persistent failure remains visible between syncs.
    var observedNetworkFabric = NetworkReconcileOutcome.noOpinion
    /// Re-registration sends a baseline before the first fresh fabric pass.
    var membershipRegistration: UInt64?
    /// What OVN calls this host, whether its uplink works, whose OVN database it
    /// is configured with, and its addresses, for the heartbeat. The dependency
    /// observation loop refreshes them.
    var chassisName: String?
    var uplinkReady: Bool?
    var nat64Ready: Bool?
    var networkDatabaseSite: UUID?
    var hostAddresses: [String]?
    /// The ports of this host's network cards, refreshed by the same loop.
    var networkPorts: [HostNetworkPort]?
    var networkPortProbe = HostNetworkPortProbe()
    /// What setting this host up again would change. Nil until the agent has
    /// looked, and on a host that Strato's installer didn't set up.
    var hostSetup: HostSetupReport?
    /// Whether, and for which assignment, this agent may change its host (#2134).
    /// From the newest sync that arrived, which can still wait behind others.
    var hostSetupPermission: HostSetupPermission?
    /// The turn of the version that runs, from the last sync that was handled. It
    /// counts only as long as the permission is the same.
    var hostSetupTurn: HostSetupPermission?
    /// The assignment for which it did, or tried to.
    var hostSetupAttempt: Int64?
    var hostSetupTask: Task<Void, Never>?
    /// As `autoUpdateStatus`, for changes by the version that already runs.
    var hostSetupStatus: ObservedAgentUpdateStatus?
    /// The answer to what an update would do here (#2136), until nobody asks anymore.
    var updatePreview: AgentUpdatePreview?
    /// The newest question that this agent has answered or is working on.
    var updatePreviewAttempt: Int64?
    var updatePreviewTask: Task<Void, Never>?
    /// Both replaced by tests.
    var makeHostChanges: @Sendable (Logger) async throws -> [HostSetupChange] = { logger in
        try await HostSetupInstaller(version: BuildInfo.version) { logger.notice("Host setup: \($0)") }.run(.automatic)
    }
    var inspectHostSetup: @Sendable () async -> HostSetupReport? = { await HostSetupPlanner.report() }
    // What this host's link-local metadata service serves its guests (STR-52),
    // written by the reconciler from each sync's `DesiredVMState.metadata`.
    // Owned here rather than by the reconciler because the guest-facing
    // listener will read the same instance.
    let metadataStore = MetadataStore()
    // The durable copy of that store (STR-56), so a restarted agent keeps
    // answering its guests even while the control plane is unreachable.
    let metadataSnapshotStore: MetadataSnapshotStore
    // One guest-facing listener per network this host serves metadata on.
    var metadataServers: MetadataServerSupervisor?
    // Debounces the durable write: a 100-VM sync applies 100 records and must
    // still cost one file write.
    var metadataPersistTrigger: CoalescingTrigger?
    // Whether the control plane we registered with speaks state sync (wire
    // protocol >= 2). Gates observed-state reports so an old control plane
    // isn't sent envelopes it logs as unknown.

    // Durable, backend-agnostic record of the VMs this agent owns, keyed by vmId.
    // `managedVMs` are actively managed by this process; `orphanedVMs` were managed
    // by a previous incarnation — their hypervisor processes may still be running,
    // so they stay routable to the right backend and their reservations keep
    // counting against host capacity until they are deleted or re-created. Both
    // sets are persisted via `manifestStore` so routing survives restarts.
    let manifestStore: VMManifestStore
    var managedVMs: [String: VMManifestEntry] = [:]
    var orphanedVMs: [String: VMManifestEntry] = [:]

    // Set when the manifest could not be read at all (STR-138), which means
    // this host's workloads are unknown — not that there are none. The agent
    // quarantines itself: it advertises no available capacity, converges
    // nothing, never writes over the file it could not read, and reports the
    // condition on every observed-state report so an operator sees it in the
    // UI rather than in one log line on the node. Cleared only by a later read
    // that actually succeeds (retried on the heartbeat, so a storage volume
    // that mounted late recovers without a restart).
    var manifestReadFailure: ManifestReadFailure?
    var manifestAbsent = false
    var snapshotInventoryAbsent = false
    var verifyingMissingInventory = false
    // Entries that exist but this build cannot route (an unrecognized
    // hypervisor type after a rollback, an undecodable spec). They keep
    // reserving capacity, block a re-create of their id, and are re-persisted
    // verbatim so rolling forward again restores them intact.
    var quarantinedWorkloads: [String: QuarantinedManifestEntry] = [:]

    // This host's vsock context-ID namespace (STR-72). In memory, but not a
    // cache: the durable copy is `VMManifestEntry.vsockCID`, which is re-read
    // into here on every manifest load — including the quarantined entries,
    // whose workloads may still be running on the CIDs they hold. A CID is
    // allocated when a VM that needs one is created and released when its
    // manifest entry goes, so the two never drift.
    var vsockCIDs = VsockCIDAllocator()

    /// Keeps the guests on this host supplied with certificates (STR-168). Nil
    /// until `start()`.
    var guestCertificates: GuestCertificateManager?
    /// What it and the guests' Workload APIs count, for the heartbeat (STR-175).
    let guestIdentityMeter = GuestIdentityMeter()
    /// Serves them to QEMU guests (STR-169). Nil off Linux and in simulation;
    /// sandboxes are served by their runtime.
    var vmGuestIdentity: VMGuestIdentityService?

    // Sandbox workload tracking (issue #417): same manifest contract as VMs,
    // kept in separate maps so the VM paths never have to filter by kind.
    // `sandboxRuntime` is the driver seam (issue #421): the Firecracker
    // runtime on Linux hosts with a guest image, the mock runtime in
    // simulation mode (issue #470), nil otherwise. With no runtime the sandbox
    // capability stays off and only orphaned entries — written by a runtime-
    // bearing incarnation, then inherited across a downgrade/restart — can
    // appear; they keep reserving capacity and can be deleted (manifest-only),
    // but cannot be re-adopted.
    var sandboxRuntime: (any SandboxRuntimeService)?
    var managedSandboxes: [String: VMManifestEntry] = [:]
    var orphanedSandboxes: [String: VMManifestEntry] = [:]

    // QEMU VM exec sessions use the same guest protocol as sandboxes but reach
    // it through the host kernel's AF_VSOCK transport (STR-82).
    let vmExecSessionManager: VMExecSessionManager
    var guestExecSessions: [String: GuestExecSessionRoute] = [:]
    /// Byte streams the control plane has open into sandboxes (STR-318).
    lazy var sandboxStreams = SandboxStreamSessions(logger: logger) { [weak self] message in
        guard let client = await self?.websocketClient else { throw WebSocketClientError.notConnected }
        try await client.sendMessage(message)
    }
    var recordedResultSendInProgress = false
    var lastOfferedRecordedResultSessionId: String?

    // Virtual size per volume, so the reconciler can tell a volume that needs
    // growing from one that is already the size the sync asks for (STR-148).
    // In memory only, and deliberately: it is a cache of something the storage
    // backend can always re-derive, and paying one `qemu-img info` per volume
    // once per agent lifetime is cheaper than persisting a second source of
    // truth that could drift from the disk.
    var volumeSizes: [String: Int64] = [:]
    /// Host-local provisioned bytes, distinct from the physical bytes written
    /// into sparse images. This is populated from each local backend image's
    /// virtual size and raised as soon as a create or grow succeeds.
    var volumeCommittedSizes: [String: Int64] = [:]

    // Snapshot artifacts this host holds (STR-150), across all three families.
    //
    // Durable, unlike `volumeSizes`, because almost none of what it holds can be
    // re-derived: a Firecracker checkpoint's fork-layout version and CPU
    // template are not recoverable from its files at all, and a qcow2 internal
    // snapshot's footprint costs a subprocess per artifact per report. The
    // control plane learns every one of these facts from the observed report,
    // so they are recorded once, when the only party that can measure them
    // does.
    //
    // The one exception is a volume snapshot's footprint, which is a `stat` of a
    // plain file the agent named — cheap enough to redo per report, and it has
    // to be, since an overlay grows after capture (STR-181). That measurement
    // lives on the report path (`SnapshotFootprint.reported`) and never comes back
    // here: this stays the memory of the capture.
    //
    // `snapshotInventoryUnreadable` is the artifact counterpart of
    // `manifestReadFailure` and does the same job: an empty inventory is
    // authoritative downstream — omission from a full list is how a deletion is
    // confirmed — so a host that could not read the file reports *no* list
    // rather than an empty one, and never writes over what it could not read.
    let snapshotRecordStore: SnapshotRecordStore
    var snapshotRecords: [UUID: SnapshotRecord] = [:]
    var snapshotInventoryUnreadable = false
    var drivingBackup: UUID?
    var cancellingBackup: UUID?
    var initialBackupReservation: UUID?

    // Sandbox exec/attach bridging and workload log shipping (issue #423).
    // The runtime's callbacks yield into these streams *synchronously*, so
    // per-session event order and per-sandbox line order survive the hop out
    // of the runtime; two pump tasks drain them into outbound WebSocket
    // messages one at a time (mirroring the ordered inbound pipeline above).
    nonisolated let sandboxExecEvents: AsyncStream<(String, GuestResourceKind, SandboxExecEvent)>
    nonisolated let sandboxExecEventsContinuation:
        AsyncStream<(String, GuestResourceKind, SandboxExecEvent)>.Continuation
    nonisolated let sandboxLogLines: BoundedLogQueue<(String, String, String)>
    var sandboxPumpsStarted = false
    // Hypervisor lifecycle transitions (STR-135): one pump per backend that
    // pushes them, all feeding a single trigger that turns bursts into
    // observed-state reports. The trigger is what keeps a host-wide power cycle
    // — stopped, started, resumed, per VM — from becoming one full report per
    // event, and what guarantees two reports are never assembling at once.
    var lifecyclePumpedTypes: Set<HypervisorType> = []
    var observedStateTrigger: CoalescingTrigger?
    // Set when a manifest write failed (disk full, permissions); the write is
    // retried on every heartbeat until it succeeds, so a transient failure only
    // leaves the on-disk manifest stale for a bounded window.
    var manifestPersistFailed = false
    // Last successful observation of each hypervisor, reported when a live query
    // exceeds its budget. Liveness must not depend on hypervisor progress: a
    // stuck hypervisor call used to block the heartbeat, so the control plane
    // read a busy agent as a dead one and failed its in-flight work (issue #516).
    // Bumped when an observed-state report starts assembling. A report that
    // overran its budget was abandoned mid-flight, so it must not transmit
    // afterwards: reports carry full-list semantics and the control plane
    // applies them in receive order, so a late one would overwrite a newer
    // report's view with stale observations (issue #516).
    var observedReportEpoch: UInt64 = 0
    var backendHealthSession: String?
    var pendingHealthReports: Set<String> = []
    var reportingBackendHealth = false
    /// The volume reads that reports have started. Each has a number, so that a
    /// late one never replaces what a newer one already told the control plane.
    var volumeReportReads = VolumeReportReads()
    var resourceEnforcementProducer = ResourceEnforcementProducer()

    // Last-known QEMU guest-agent info per VM (issue #563), refreshed off the
    // hot path by a throttled slow poll and read verbatim into each
    // `ObservedVMState`. Keeping the probe out of `sendObservedStateReport`
    // means a qga round-trip (which routinely times out for a guest with no
    // agent) never delays the report itself. Wholesale-replaced each refresh, so
    // entries for gone or no-longer-running VMs prune themselves.
    var guestInfoCache: [String: GuestInfo] = [:]
    var guestConfigObservationCache: [String: GuestConfigObservation] = [:]
    var guestAgentObservationCache: [String: GuestAgentObservation] = [:]
    var lastGuestAgentRefresh: ContinuousClock.Instant?
    // Last-known balloon memory stats per VM (issue #567), maintained by the
    // same slow poll with the same lifecycle as `guestInfoCache`.
    var memoryStatsCache: [String: VMMemoryStats] = [:]
    /// When the guest-info cache was last refreshed, to throttle probing to the
    /// slow-poll cadence regardless of how often reports/heartbeats fire.
    var lastGuestInfoRefresh: ContinuousClock.Instant?
    /// Minimum spacing between guest-info refreshes.
    static let guestInfoRefreshInterval: Duration = .seconds(30)

    // The CoreDNS this host will run, resolved once at network-service setup.
    // Nil means the host cannot answer on a resolver address at all — no
    // binary, the feature disabled here, or user-mode networking — which is
    // exactly what `AgentRegisterMessage.resolverCapable` reports.
    var resolverBinaryPath: String?
    // Owns the host's single CoreDNS, which serves every resolver-enabled
    // network this host has a local NIC on. Held here as well as inside the
    // network service so that a stop can leave it to the next agent.
    var resolverSupervisor: ResolverSupervisor?
    // Writes FRR's config at a BGP site (STR-435). Nil when the operator manages
    // FRR, and on hosts without OVN networking.
    var frrConfigurator: FRRConfigurator?
    // Whether the last sync put this host at a BGP site. Nil before the first.
    var isAtBGPSite: Bool?
    // The hosts that this one has BGP sessions with, by address (STR-447). Nil
    // unless this host is at a peered site.
    var peeredHosts: [String]?
    // Does this host's part for the Ceph cluster of its site (STR-157). Nil in
    // simulation mode and on macOS.
    var cephCluster: CephClusterReconciler?
    // Looks at a Ceph cluster that Strato doesn't run (STR-158). Nil likewise.
    var cephObserver: CephObserver?
    // Manages the S3 gateway of this agent's site when the control plane picked
    // it for that. Nil in simulation mode.
    var objectStorage: ObjectStorageManager?
    /// The S3 credentials of this host's VMs, for the metadata service.
    var bucketCredentials: BucketCredentials?
    // The networking backend actually selected at startup (config value plus
    // platform fallbacks). Drives the typed networking report at registration:
    // a Linux agent configured for user-mode networking must not claim
    // OVN/VM-to-VM support.
    var effectiveNetworkMode: NetworkMode = .user
    // Whether the selected network service is currently connected. An OVN
    // agent whose OVN/OVS connection failed must report no overlay networking,
    // or the scheduler would place VM-to-VM workloads on a backend that will
    // throw notConnected. A failed connection is retried in the background
    // (`loops.networkReconnect`) and again at each registration, so a fixed
    // host recovers eligibility without a restart.
    var networkServiceConnected = false
    // Whether that retry loop is running.
    var networkReconnectLoopActive = false
    // Periodic dependency inspection is deliberately independent of the
    // heartbeat task: a slow systemd/virsh/OVS probe may make its observation
    // late, but can never make a live agent miss liveness reports.
    var dependencyManager: NodeDependencyManager?
    // Host and per-workload pressure samples are refreshed on their own loop.
    // Heartbeats and reconciliation only read these caches, so procfs/cgroup
    // latency is never on either liveness path.
    var hostResourceTelemetry: HostResourceTelemetry?
    var workloadResourceTelemetry: [String: WorkloadResourceTelemetry] = [:]
    // The QEMU driver, kept typed as well as in `hypervisorServices` so the
    // registration path can hand it what only the host preflight knows: whether
    // this host's libvirt can back a guest vTPM. Nil off Linux, where the
    // native Apple driver has no emulated TPM implementation.
    var libvirtService: LibvirtService?
    var sandboxJailerBlockedReason: String?
    /// Live host-range failure under `required`, refreshed by preflight on
    /// every registration and checked again on the create path.
    var sandboxJailerUIDRangeBlockedReason: String?
    var sandboxJailCreationBlockedReason: String? {
        sandboxJailerBlockedReason
            ?? sandboxJailerUIDRangeBlockedReason
    }
    // The resolved jail layout, built unconditionally at start() — even an
    // unjailed agent needs it to tear down jailed leftovers from a previous
    // life. Nil only when this build/host has no sandbox runtime at all.
    var sandboxJailerConfig: SandboxJailerConfig?
    // Whether *new* sandboxes get the jailer barrier. A sandbox NIC lives in
    // the jail's network namespace, so without the barrier there is nowhere to
    // put it and networked specs are refused (issue STR-100).
    var sandboxJailNewSandboxes = false
    /// What the last registration told the control plane about burstable limits.
    var resourceClassEnforcement: [WorkloadResourceClassEnforcement] = []
    /// Bootstrap copy populated from the manifest before the Firecracker
    /// runtime exists. The runtime receives this complete namespace and owns
    /// subsequent sandbox/template leases.
    var sandboxJailUIDs: SandboxJailUIDAllocator

    // Cross-VM reconciliation lanes are concurrent. This ledger closes the
    // stale-snapshot race between reading host inventory and committing the
    // manifest entry that makes a successful growth visible to later reads.
    var capacityAdmissionLedger = HostCapacityAdmissionLedger()
    var retainedSuspensionClaims: [String: HostCapacityClaim] = [:]
    var capacityManifestRevision: UInt64 = 0
    var bootCapacityClaims: [String: HostCapacityClaim] = [:]
    /// Managed identities whose historical VM-side bytes could not be adopted
    /// on this sync. Creation must fail closed for these IDs: materializing the
    /// source image would silently replace the guest's changed boot disk.
    var volumeAdoptionFailures: [String: String] = [:]
    /// Authoritative volume desires from the latest sync. VM boot uses this
    /// rather than `VMSpec.diskBytes`, which is a scheduler reservation and can
    /// lag an independent managed boot-volume resize (STR-242).
    var desiredVolumeStates: [String: DesiredVolumeState] = [:]
    /// Whether a sync has filled `desiredVolumeStates` since this process started.
    /// Until then the agent doesn't know which Ceph volumes to look for, so it
    /// can't list the volumes of this host.
    var hasReceivedDesiredVolumes = false
    /// The authoritative per-VM volume sequence from the latest VMSpec. Its
    /// `bootOrder` integers are informational; attachment reconciliation uses
    /// this sequence instead of sorting them again (STR-308).
    var desiredVMVolumeSpecs: [String: [VolumeSpec]] = [:]
    /// Previous live libvirt counter sample per volume. Kept only long enough
    /// to turn monotonic counters into the rate sent with observed state; it is
    /// not convergence state and deliberately does not survive a restart.
    var volumeIOCounterSamples: [String: (sample: VolumeIOCounterSample, sampledAt: ContinuousClock.Instant)] = [:]

    var isSimulationMode: Bool { configuration.simulation?.enabled ?? false }
    // The observed-state report reads this cache without starting subprocesses.
    // Registration forces a scan; heartbeats refresh it on a bounded cadence.
    let storageDeviceInventory: StorageDeviceInventoryCache

    var svidManager: SVIDManager?

    var desiredStatePoller: DesiredStatePoller<ContinuousClock>?
    var protocolAgreement: Strato_Agent_V1_ProtocolAgreement?

    // Set when a failure is unrecoverable (e.g. the agent's identity was
    // rejected); start() rethrows it so the process exits non-zero instead
    // of idling disconnected.
    var terminalError: Error?
    // Set after a successful self-update binary swap (issue #432): stop() is
    // about to run and the process must exit with
    // `AgentUpdater.restartExitCode` so the supervisor (Restart=on-failure)
    // starts the new binary. `AgentLifecycle` reads it for the exit code, and
    // so does its watchdog, which must not wait for this actor.
    nonisolated let restartAfterUpdate = Mutex(false)
    var updateRestartPending: Bool {
        get { restartAfterUpdate.withLock { $0 } }
        set { restartAfterUpdate.withLock { $0 = newValue } }
    }
    // Declarative auto-update state (issue #434). `autoUpdateStatus` is the
    // blocked/failed reason carried on observed-state reports so the control
    // plane's rollout can tell "waiting on a precondition" from "the update
    // itself failed". `attemptedAutoUpdateArtifacts` remembers artifacts
    // already tried this process lifetime, by checksum, with the time of the
    // assignment that asked for it: retrying a failed artifact on every sync
    // would loop downloads (or, for an artifact whose binary reports the wrong
    // version, restart-loop the agent), and the control plane halts the rollout
    // on the reported failure anyway. A later assignment is somebody asking for
    // another try. Assignments from older control planes have no time (0).
    var autoUpdateStatus: ObservedAgentUpdateStatus?
    var attemptedAutoUpdateArtifacts: [String: Int64] = [:]
    /// Set once this agent has read its saved state.
    var updateParticipant: AgentUpdateParticipant?

    init(agentID: String, webSocketURL: String, configuration: AgentRuntimeConfiguration, logger: Logger) {
        self.configuration = configuration
        self.initialAgentID = agentID
        self.webSocketURL = webSocketURL
        self.logger = logger
        self.loops = AgentBackgroundLoops(logger: logger)
        self.sandboxJailUIDs = SandboxJailUIDAllocator(uidBase: configuration.sandboxJailerUidBase)
        if configuration.simulation?.enabled == true {
            self.storageDeviceInventory = StorageDeviceInventoryCache(observer: { nil })
        } else {
            let storageDeviceProbe = BlockDeviceInventoryProbe()
            self.storageDeviceInventory = StorageDeviceInventoryCache(
                observer: { await storageDeviceProbe.observe() })
        }
        self.manifestStore = VMManifestStore(
            path: (configuration.vmStoragePath as NSString).appendingPathComponent("vm-manifest.json"),
            logger: logger
        )
        self.snapshotRecordStore = SnapshotRecordStore(
            path: (configuration.vmStoragePath as NSString).appendingPathComponent("snapshot-records.json"),
            logger: logger
        )
        // Beside the VM manifest, because it answers the same question about
        // the same workloads and shares its lifetime (STR-56).
        self.metadataSnapshotStore = MetadataSnapshotStore(
            path: (configuration.vmStoragePath as NSString).appendingPathComponent("instance-metadata.json"),
            logger: logger
        )
        self.vmExecSessionManager = VMExecSessionManager(logger: logger)

        let (stream, continuation) = AsyncStream.makeStream(of: ControlPlaneInboundFrame.self)
        self.inboundMessages = stream
        self.inboundContinuation = continuation

        let (execEvents, execContinuation) = AsyncStream.makeStream(
            of: (String, GuestResourceKind, SandboxExecEvent).self)
        self.sandboxExecEvents = execEvents
        self.sandboxExecEventsContinuation = execContinuation

        let lastDropLog = Mutex(ContinuousClock.now.advanced(by: .seconds(-30)))
        self.sandboxLogLines = BoundedLogQueue { snapshot, dropped, reason in
            guard dropped > 0 else { return }
            let report = lastDropLog.withLock { previous in
                let now = ContinuousClock.now
                guard previous.duration(to: now) >= .seconds(30) else { return false }
                previous = now
                return true
            }
            if report {
                logger.warning(
                    "Shedding sandbox workload logs",
                    metadata: [
                        "dropped_total": .stringConvertible(snapshot.dropped),
                        "queued_bytes": .stringConvertible(snapshot.bytes),
                        "reason": .string(reason.rawValue),
                    ])
            }
        }
    }
}
