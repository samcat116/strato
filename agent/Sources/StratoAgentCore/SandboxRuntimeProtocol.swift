import Foundation
import StratoShared

/// Driver seam for the sandbox runtime (issue #421): the reconciler's sandbox
/// work items route here, exactly as VM items route to `HypervisorService`
/// implementations. `FirecrackerSandboxRuntime` is the shipping driver (Linux
/// only); `MockSandboxRuntime` backs simulation mode (issue #470). On builds
/// with neither, `Agent.sandboxRuntime` stays nil, the sandbox capability
/// stays off, and sandbox work reaching a nil runtime fails permanently with
/// `SandboxRuntimeError.runtimeUnavailable`.
///
/// Method contracts mirror `HypervisorService`: every operation must be
/// idempotent at the "already satisfied" level, because level-triggered syncs
/// re-drive any step whose effect was not yet observed. The exec/log surface
/// (issue #423) is stream-shaped instead: sessions are keyed by the control
/// plane's sessionId and end with exactly one terminal event.
public protocol SandboxRuntimeService: SandboxStreamOpener {
    /// Durable shadow VMM capacity, retained until process death is proved.
    /// Unknown evidence must fail admission closed.
    func suspensionValidationReservations() async throws -> [String: HostReservation]

    /// Local desired/applied evidence; not a capability advertisement.
    func resourceEnforcementEvidence(
        sandboxId: String, application: ResourceEnforcementProducer.Application,
        desired: BurstableResourceLimits
    ) async -> WorkloadResourceLimitsEvidence
    func resourceLimitsEvidence(sandboxId: String, desired: BurstableResourceLimits) async
        -> WorkloadResourceLimitsEvidence
    /// Whether every sandbox owned by this runtime must have a durable host
    /// UID/GID assignment. Simulation runtimes occupy no host identity
    /// namespace and therefore keep this false.
    var requiresJailUID: Bool { get }

    /// Reserve this sandbox's host identity before any host artifact is
    /// chowned or any VMM is spawned. Real jailer runtimes return a lease;
    /// runtimes with no host uid namespace (the simulation mock) return nil.
    func leaseJailUID(for sandboxId: String) async throws -> SandboxJailUIDLease?

    /// Commit a freshly persisted lease. Until this call, a legacy duplicate
    /// claim remains poisoned at both its old and proposed identities so
    /// another reconcile lane cannot observe a temporarily exclusive uid.
    func commitJailUID(_ lease: SandboxJailUIDLease) async

    /// Undo a failed create, but only when its lease actually introduced the
    /// assignment. See `SandboxJailUIDAllocator.rollBack(_:)`.
    func rollBackJailUID(_ lease: SandboxJailUIDLease) async

    /// Re-claim a durable manifest assignment during adoption or a recovered
    /// manifest read. Conflict is reported rather than silently shared.
    func reserveJailUID(_ uid: UInt32, for sandboxId: String) async -> SandboxJailUIDReservation

    /// Release an identity only after the sandbox process and UID-owned host
    /// artifacts are proven gone. Failure must be visible to the manifest
    /// owner so it never forgets a claim the allocator retained.
    func releaseJailUID(for sandboxId: String) async throws

    /// Prove that no process or host artifact can still be reached through
    /// this identity before a failed create rolls its durable lease back.
    /// Jailer runtimes must fail closed: returning normally is the proof that
    /// the caller may remove the manifest claim. The sandbox's checkpoints
    /// stay, owned by the agent; only a delete removes them.
    func prepareJailUIDRelease(for sandboxId: String, jailUID: UInt32?) async throws

    /// Refresh the required-jailer preflight gate on control-plane
    /// registration. Existing sandboxes remain operable while new creates
    /// follow the latest host identity-range evidence.
    func updateJailerBlockedReason(_ reason: String?) async

    /// Refresh what the host can prove about burstable limits. Without it a
    /// runtime refuses burstable sandboxes.
    func updateBurstableEnforcement(_ enforcement: WorkloadResourceClassEnforcement) async

    /// Materialize the sandbox's rootfs from its OCI image and define the
    /// microVM (ends "exists, not running" — `SandboxStatus.stopped`).
    func createSandbox(
        sandboxId: String,
        spec: SandboxSpec,
        registryCredential: RegistryCredential?,
        networkAttachments: [ResolvedNetworkAttachment]
    ) async throws

    func bootSandbox(sandboxId: String) async throws

    /// Whether a managed sandbox's microVM is proven gone while its disk is
    /// still here, as after a crash or a host reboot. `bootSandbox` can't start
    /// such a sandbox until `rebuildSandbox` has given it a new microVM.
    func hasLostMicroVM(sandboxId: String) async -> Bool

    /// Give a sandbox that lost its microVM a new one on the disk it has. Ends
    /// "exists, not running", like `createSandbox`.
    func rebuildSandbox(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment]) async throws

    func shutdownSandbox(sandboxId: String) async throws

    /// Publish current intent before reconciliation awaits network/storage.
    /// Stale generations never invalidate a newer suspension admission.
    func noteSandboxIntent(sandboxId: String, generation: Int64, desiredRunning: Bool) async

    func noteSandboxIdleControlPlane(_ desired: DesiredSandboxState) async
    func sampleSandboxIdleActivity(sandboxId: String) async -> SandboxIdleActivityReport?

    /// Prepare an automatic-policy claim from runtime-authoritative evidence.
    /// This does not suspend; the host-admitted Agent wrapper must perform it.
    func prepareIdleSuspension(sandboxId: String, policy: SandboxIdlePolicy) async -> SandboxIdlePolicy.Verdict

    /// STR-312's sole suspension entry point. Automatic callers must have
    /// supplied known eligibility and admitted no commands/sessions. Unsupported
    /// runtimes fail; mock lifecycle is not evidence of memory reclamation.
    /// A checkpoint that takes more than `storageBudgetBytes`, together with
    /// the one it replaces, is refused before the guest is touched.
    func suspendSandbox(sandboxId: String, generation: Int64, automatic: Bool, storageBudgetBytes: Int64) async throws

    /// Disabled-by-default automatic hook; requires a negotiated guest transport
    /// and durable CP admission fencing. Manual callers use the existing method.
    func suspendSandbox(sandboxId: String, fence: SandboxAutomaticSuspensionFence, storageBudgetBytes: Int64)
        async throws

    /// Durable local evidence; consumers cannot infer suspension from Stopped.
    func suspensionRecord(sandboxId: String) async throws -> SandboxSuspensionRecord?
    func suspensionStorage(sandboxId: String) async throws -> SandboxSuspensionStorage
    func resumeSuspension(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment]) async throws
    func resumeSuspension(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment], expectedGeneration: Int64)
        async throws

    /// Gracefully stop (best effort) and remove the sandbox from this host.
    func deleteSandbox(sandboxId: String) async throws

    /// Teardown using the identity recorded in the manifest. This path is
    /// deliberately usable for a legacy duplicate claim: it may destroy that
    /// existing jail, but it never authorizes constructing a new one.
    func deleteSandbox(sandboxId: String, jailUID: UInt32?) async throws

    /// Reconnect an orphan's Firecracker session and return its observed
    /// status, so the reconciler can plan the remaining convergence steps.
    func adoptSandbox(sandboxId: String, spec: SandboxSpec) async throws -> SandboxStatus

    /// Reconnect an existing jail using its recorded identity, including a
    /// legacy identity that is intentionally poisoned against new allocation.
    func adoptSandbox(
        sandboxId: String, spec: SandboxSpec, jailUID: UInt32?
    ) async throws -> SandboxStatus

    func getSandboxStatus(sandboxId: String) async throws -> SandboxStatus

    /// Exit code of an `.exited` sandbox's workload, when the guest agent
    /// reported one over vsock.
    func exitCode(sandboxId: String) async -> Int?

    // MARK: Snapshots / checkpoint-resume (issue #426)

    /// Checkpoint the sandbox: drain host↔guest connections, pause the
    /// microVM, capture guest memory + vmstate via the Firecracker snapshot
    /// API, copy the rootfs while paused, then resume (`.resume`) or stay
    /// stopped (`.stop`). The runtime owns the artifact layout (host-side,
    /// beside the sandbox) and reports sizes + the Firecracker version the
    /// snapshot is tied to.
    func snapshotSandbox(
        sandboxId: String, snapshotId: String, mode: SandboxSnapshotMode
    ) async throws -> SandboxSnapshotResult

    /// Restore the sandbox in place from one of its snapshots: tear down the
    /// current microVM process, re-stage the checkpointed rootfs, spawn a
    /// fresh Firecracker, load the snapshot, resume, and confirm the guest
    /// answers. Same identity — the vsock wiring and the NIC come back under
    /// their original names, both derived from the sandbox id, so nothing in
    /// the snapshotted device topology has moved.
    /// `artifacts` is non-nil when the archive is not on this host: the
    /// runtime stages it from the signed, checksummed download descriptors
    /// before loading (cross-agent restore, issue #428).
    /// `networkAttachments` is what the caller re-realized for this sandbox
    /// before the restore, because a resumed guest transmits immediately: the
    /// whole host-side attachment has to exist before the load, not after
    /// (STR-104).
    func restoreSandbox(
        sandboxId: String, snapshotId: String,
        artifacts: [SandboxSnapshotArtifactDescriptor]?,
        networkAttachments: [ResolvedNetworkAttachment]
    ) async throws
    func restoreSandbox(
        sandboxId: String, snapshotId: String,
        artifacts: [SandboxSnapshotArtifactDescriptor]?, networkAttachments: [ResolvedNetworkAttachment],
        expectedGeneration: Int64
    ) async throws

    /// Stream a snapshot's artifacts to the pre-signed upload targets, one
    /// sequential PUT per artifact (off-node export, issue #428). Idempotent:
    /// each PUT replaces the object at its deterministic key.
    func exportSandboxSnapshot(
        sandboxId: String, snapshotId: String,
        uploads: [SandboxSnapshotArtifactUploadTarget]
    ) async throws

    /// Remove a snapshot's artifacts from this host. Idempotent: deleting a
    /// snapshot that left no files (or was already deleted) succeeds.
    func deleteSandboxSnapshot(sandboxId: String, snapshotId: String) async throws

    // MARK: Exec sessions and workload logs (issue #423)

    /// Start an exec session inside a running sandbox: spawn `request.command`
    /// in the workload's container context over a dedicated guest connection.
    ///
    /// Returns once the guest confirmed the spawn (after emitting `.started`
    /// through `events`); throws if the sandbox is unknown or the guest
    /// refused/failed the spawn. After a successful return, `events` receives
    /// the session's `.output` records in guest order, ending with exactly one
    /// terminal event: `.exited` (process reaped) or `.closed` (channel died,
    /// sandbox stopped, or `closeExec`).
    func startExec(
        sandboxId: String,
        sessionId: String,
        request: SandboxExecRequest,
        events: @escaping @Sendable (SandboxExecEvent) -> Void
    ) async throws

    /// Write stdin bytes to a live exec session and/or close its stdin.
    func sendExecInput(sessionId: String, data: Data?, eof: Bool) async throws

    /// Resize a live exec session's PTY.
    func resizeExec(sessionId: String, rows: Int, cols: Int) async throws

    /// Tear down an exec session: closing the guest connection kills the exec
    /// process group. Idempotent; no event is emitted for a session closed
    /// this way (the requester already knows).
    func closeExec(sessionId: String) async

    /// Install the handler that receives the workload's stdout/stderr, one
    /// assembled line at a time, as `(sandboxId, stream, line)`. Lines for one
    /// sandbox are delivered in order. Set once, at agent startup, before any
    /// sandbox runs.
    func setSandboxLogHandler(_ handler: @escaping @Sendable (String, String, String) -> Void) async

    /// The control-plane WebSocket dropped. Ends every live exec session (the
    /// control plane tears down its side but cannot send `guestExecClose`
    /// over a dead socket — closing guest-side kills the exec process groups,
    /// so quiet processes don't outlive their frontends) and suspends log
    /// follows so workload output stays in the guest ring buffer instead of
    /// being consumed toward a socket that cannot deliver it.
    func controlPlaneDisconnected() async

    /// The control-plane WebSocket is (re)established: resume log follows for
    /// live sandboxes, picking up from each sandbox's seq checkpoint.
    /// Idempotent — a follow that is already running is left alone.
    func controlPlaneConnected() async
}

/// Non-jailing runtimes occupy no host UID/GID namespace. Defaults keep that
/// fact out of every mock while the real Firecracker runtime overrides all
/// four operations with its manifest-backed allocator.
extension SandboxRuntimeService {
    public func hasLostMicroVM(sandboxId: String) async -> Bool { false }
    public func rebuildSandbox(
        sandboxId: String, networkAttachments: [ResolvedNetworkAttachment]
    ) async throws {
        throw SandboxRuntimeError.unsupportedStep("rebuild")
    }
    public func suspensionValidationReservations() async throws -> [String: HostReservation] { [:] }
    public func noteSandboxIdleControlPlane(_ desired: DesiredSandboxState) async {}
    public func sampleSandboxIdleActivity(sandboxId: String) async -> SandboxIdleActivityReport? { nil }
    public func prepareIdleSuspension(
        sandboxId: String, policy: SandboxIdlePolicy
    ) async -> SandboxIdlePolicy.Verdict {
        policy.enabled ? .unsupportedBackend : .disabled
    }
    public func restoreSandbox(
        sandboxId: String, snapshotId: String,
        artifacts: [SandboxSnapshotArtifactDescriptor]?, networkAttachments: [ResolvedNetworkAttachment],
        expectedGeneration: Int64
    ) async throws {
        try await restoreSandbox(
            sandboxId: sandboxId, snapshotId: snapshotId,
            artifacts: artifacts, networkAttachments: networkAttachments)
    }
    public func resumeSuspension(
        sandboxId: String, networkAttachments: [ResolvedNetworkAttachment], expectedGeneration: Int64
    ) async throws {
        try await resumeSuspension(sandboxId: sandboxId, networkAttachments: networkAttachments)
    }

    public func suspendSandbox(
        sandboxId: String, fence: SandboxAutomaticSuspensionFence, storageBudgetBytes: Int64
    ) async throws {
        throw SandboxRuntimeError.notSnapshottable("automatic suspension transport is not configured")
    }

    public func openStream(
        sandboxId: String, sessionId: String, target: SandboxStreamTarget
    ) async throws -> any GuestByteStream {
        throw SandboxStreamError(.unsupported)
    }
    public func closeStream(sessionId: String) async {}

    public func noteSandboxIntent(sandboxId: String, generation: Int64, desiredRunning: Bool) async {}
    public func suspendSandbox(
        sandboxId: String, generation: Int64, automatic: Bool, storageBudgetBytes: Int64
    ) async throws {
        throw SandboxRuntimeError.notSnapshottable("this runtime does not implement durable suspension")
    }
    public func suspensionRecord(sandboxId: String) async throws -> SandboxSuspensionRecord? { nil }
    public func suspensionStorage(sandboxId: String) async throws -> SandboxSuspensionStorage {
        throw SandboxRuntimeError.notSnapshottable("this runtime cannot size a durable suspension")
    }
    public func resumeSuspension(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment]) async throws {
        throw SandboxRuntimeError.notSnapshottable("this runtime cannot resume a durable suspension")
    }
    public func resourceEnforcementEvidence(
        sandboxId: String, application: ResourceEnforcementProducer.Application,
        desired: BurstableResourceLimits
    ) async -> WorkloadResourceLimitsEvidence {
        .sample(limits: desired, boundary: nil, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes)
    }

    public func resourceLimitsEvidence(sandboxId: String, desired: BurstableResourceLimits) async
        -> WorkloadResourceLimitsEvidence
    {
        .sample(limits: desired, boundary: nil, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes)
    }
    public var requiresJailUID: Bool { false }
    public func leaseJailUID(for sandboxId: String) async throws -> SandboxJailUIDLease? { nil }
    public func commitJailUID(_ lease: SandboxJailUIDLease) async {}
    public func rollBackJailUID(_ lease: SandboxJailUIDLease) async {}
    public func reserveJailUID(_ uid: UInt32, for sandboxId: String) async -> SandboxJailUIDReservation {
        .reserved
    }
    public func releaseJailUID(for sandboxId: String) async throws {}
    public func prepareJailUIDRelease(for sandboxId: String, jailUID: UInt32?) async throws {}
    public func updateJailerBlockedReason(_ reason: String?) async {}
    public func updateBurstableEnforcement(_ enforcement: WorkloadResourceClassEnforcement) async {}
    public func deleteSandbox(sandboxId: String, jailUID: UInt32?) async throws {
        try await deleteSandbox(sandboxId: sandboxId)
    }
    public func adoptSandbox(
        sandboxId: String, spec: SandboxSpec, jailUID: UInt32?
    ) async throws -> SandboxStatus {
        try await adoptSandbox(sandboxId: sandboxId, spec: spec)
    }
}

/// What one completed sandbox snapshot left on disk (issue #426): the input
/// for the agent's `SandboxSnapshotStatusResponse` back to the control plane.
public struct SandboxSnapshotResult: Sendable {
    public let memorySizeBytes: Int64
    public let vmstateSizeBytes: Int64
    /// What the root disk occupies.
    public let rootfsSizeBytes: Int64
    /// The root disk's size, which is more when it is sparse.
    public let rootfsLogicalBytes: Int64
    /// The agent-owned directory holding the snapshot artifacts.
    public let storagePath: String
    /// `vmm_version` of the Firecracker that took the snapshot.
    public let firecrackerVersion: String
    /// Guest init protocol captured with the checkpoint. Capture requires a
    /// verified current guest, so every new result carries this value.
    public let guestControlProtocolVersion: Int
    /// Fork-safe artifact layout advertised by the runtime. Nil means the
    /// snapshot was captured unjailed or by a runtime predating this signal.
    public let forkLayoutVersion: Int?
    /// Firecracker CPU template the checkpointed guest booted with (issue
    /// #428); nil for a passthrough guest, which only restores on identical
    /// CPU models.
    public let cpuTemplate: String?
    /// Latest expiry of any identity credential the guest had been handed at
    /// capture (`SandboxCredentialLedger`). The Unix epoch means none; nil
    /// means the host cannot say, which refuses a fork.
    public let guestCredentialNotAfter: Date?

    public var totalSizeBytes: Int64 { memorySizeBytes + vmstateSizeBytes + rootfsSizeBytes }
    /// What an export of the snapshot carries.
    public var exportSizeBytes: Int64 { memorySizeBytes + vmstateSizeBytes + rootfsLogicalBytes }

    public init(
        memorySizeBytes: Int64,
        vmstateSizeBytes: Int64,
        rootfsSizeBytes: Int64,
        rootfsLogicalBytes: Int64? = nil,
        storagePath: String,
        firecrackerVersion: String,
        guestControlProtocolVersion: Int,
        forkLayoutVersion: Int? = nil,
        cpuTemplate: String? = nil,
        guestCredentialNotAfter: Date? = nil
    ) {
        self.memorySizeBytes = memorySizeBytes
        self.vmstateSizeBytes = vmstateSizeBytes
        self.rootfsSizeBytes = rootfsSizeBytes
        self.rootfsLogicalBytes = rootfsLogicalBytes ?? rootfsSizeBytes
        self.storagePath = storagePath
        self.firecrackerVersion = firecrackerVersion
        self.guestControlProtocolVersion = guestControlProtocolVersion
        self.forkLayoutVersion = forkLayoutVersion
        self.cpuTemplate = cpuTemplate
        self.guestCredentialNotAfter = guestCredentialNotAfter
    }
}

/// Sandbox actuation failures raised by the Agent's reconcile routing (the
/// runtime's own errors surface as-is).
public enum SandboxRuntimeError: Error, LocalizedError, ClassifiableError, Sendable {
    /// This build has no sandbox runtime driver. Permanent: retrying cannot
    /// grow one, only a new agent binary can (issue #421).
    case runtimeUnavailable
    /// The agent has no record of the sandbox.
    case sandboxNotFound(String)
    /// The reconciler planned a step outside the sandbox vocabulary
    /// (pause/resume have no sandbox meaning in v1). Permanent: replanning
    /// the same generation yields the same step.
    case unsupportedStep(String)
    /// An orphaned sandbox's Firecracker process is gone, so there is nothing
    /// to re-attach. The Agent catches this during adoption and re-creates the
    /// sandbox from its desired entry (mirroring the VM path).
    case adoptionTargetGone(String)
    /// An exec input/resize referenced a session this runtime is not tracking
    /// (never started, or already ended). The Agent answers with
    /// `guestExecClosed` so the control plane tears its side down.
    case execSessionNotFound(String)
    /// The sandbox requested a NIC this host or this code path cannot realize:
    /// an unjailed agent (a sandbox NIC lives in the jail's network namespace),
    /// a NIC the network service resolved to something other than a TAP, a
    /// Firecracker too old to repoint a restored network device, or a fork
    /// whose NIC shape disagrees with the checkpoint's device set (STR-104).
    /// Permanent: only a host/config change, or new agent code,
    /// can satisfy it. The reason says which (issue STR-100).
    case networkingUnsupported(String)
    /// Setting up the jailer barrier (issue #425) failed host-side — chroot
    /// staging, ownership, or the network namespace. Transient: these are
    /// filesystem/tooling operations a retry can succeed at once the host
    /// condition (disk pressure, an iproute2 hiccup) clears.
    case jailSetupFailed(String)
    /// This sandbox has no exclusive manifest-backed jail identity. Permanent:
    /// a missing/colliding record must be adopted or replaced by a create that
    /// persists a fresh allocation; retrying the same plan cannot make sharing
    /// an identity safe.
    case jailIdentityUnavailable(String)
    /// `sandbox_jailer_mode = "required"` is unmet on this host, so creating
    /// a sandbox (which would have to run unjailed) is refused; existing
    /// sandboxes are still adopted and torn down. Permanent: only a host or
    /// config change (and an agent restart) can satisfy the mode.
    case jailerRequiredUnavailable(String)
    /// A checkpoint or restore is in flight for this sandbox, so lifecycle
    /// operations that would race it (boot, stop, exec) are refused.
    /// Transient by construction: the checkpoint finishes.
    case checkpointInProgress(String)
    /// The referenced snapshot has no artifacts on this host.
    case snapshotNotFound(sandboxId: String, snapshotId: String)
    /// The sandbox has no state worth checkpointing (never booted), or its
    /// state cannot be captured.
    case notSnapshottable(String)
    /// The checkpoint can't become a second sandbox, because the guest frozen in
    /// it can't be given random state of its own. Permanent: the guest is part of
    /// the checkpoint.
    case notForkable(String)
    /// No Firecracker on this host reads the snapshot's format. Blocked: someone
    /// has to put the version that took it on the host, and then it works. The
    /// version is nil when the snapshot doesn't say, as one from another host.
    case snapshotNeedsFirecracker(version: String?, installed: String)
    /// Copying or moving snapshot artifacts failed host-side. Transient:
    /// disk pressure or an I/O hiccup a retry can clear.
    case snapshotIOFailed(String)
    /// A warm-start step failed (issue #426): template staging, the held-state
    /// handshake, or the post-restore launch. Transient: every warm failure
    /// falls back to (or is retried as) a cold boot.
    case warmStartFailed(String)
    /// A host property this operation depends on could not be read — the
    /// Firecracker version behind snapshot network remapping (STR-104), say.
    /// Transient, and deliberately distinct from `networkingUnsupported`: "the
    /// host cannot" is permanent, but "we could not find out" is a probe that
    /// timed out or failed to spawn, which a retry clears.
    case hostCapabilityUnknown(String)

    public var failureClassification: FailureClassification {
        switch self {
        case .runtimeUnavailable, .unsupportedStep, .networkingUnsupported, .jailerRequiredUnavailable,
            .jailIdentityUnavailable, .notSnapshottable, .notForkable, .snapshotNotFound:
            return .permanent
        case .snapshotNeedsFirecracker:
            return .blocked
        case .sandboxNotFound, .adoptionTargetGone, .execSessionNotFound, .jailSetupFailed,
            .checkpointInProgress, .snapshotIOFailed, .warmStartFailed, .hostCapabilityUnknown:
            return .transient
        }
    }

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "this agent build does not include the sandbox runtime (issue #421)"
        case .sandboxNotFound(let id):
            return "sandbox not found: \(id)"
        case .unsupportedStep(let step):
            return "step '\(step)' is not supported for sandbox workloads"
        case .adoptionTargetGone(let reason):
            return "sandbox adoption target gone: \(reason)"
        case .execSessionNotFound(let sessionId):
            return "exec session not found: \(sessionId)"
        case .networkingUnsupported(let reason):
            return "this sandbox's NIC cannot be realized: \(reason)"
        case .jailSetupFailed(let reason):
            return "sandbox jail setup failed: \(reason)"
        case .jailIdentityUnavailable(let reason):
            return "sandbox jail identity unavailable: \(reason)"
        case .jailerRequiredUnavailable(let reason):
            return "sandbox_jailer_mode is 'required' but the jailer is unusable: \(reason)"
        case .checkpointInProgress(let id):
            return "a checkpoint or restore is in progress for sandbox \(id)"
        case .snapshotNotFound(let sandboxId, let snapshotId):
            return "snapshot \(snapshotId) of sandbox \(sandboxId) has no artifacts on this host"
        case .notSnapshottable(let reason):
            return "sandbox cannot be checkpointed: \(reason)"
        case .notForkable(let reason):
            return "this snapshot cannot be forked: \(reason)"
        case .snapshotNeedsFirecracker(let version?, let installed):
            return "this was saved by Firecracker \(version), and this host has \(installed), which can't load it. "
                + "Put firecracker and jailer \(version) in \(FirecrackerInstallations.directory(ofVersion: version))"
        case .snapshotNeedsFirecracker(nil, let installed):
            return "this was saved by another version of Firecracker than \(installed), which this host has. "
                + "Put firecracker and jailer of the host that saved it in "
                + FirecrackerInstallations.directory(ofVersion: "<its version>")
        case .snapshotIOFailed(let reason):
            return "snapshot artifact I/O failed: \(reason)"
        case .warmStartFailed(let reason):
            return "sandbox warm start failed: \(reason)"
        case .hostCapabilityUnknown(let reason):
            return "a host capability this needs could not be determined: \(reason)"
        }
    }
}
