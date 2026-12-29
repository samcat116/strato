import Fluent
import Vapor
import Foundation
import StratoShared

/// Represents the format of a volume disk image
public enum VolumeFormat: String, Codable, CaseIterable, Sendable {
    case qcow2 = "qcow2"
    case raw = "raw"
}

/// Represents the type of volume
public enum VolumeType: String, Codable, CaseIterable, Sendable {
    case boot = "boot"  // Boot disk for VM
    case data = "data"  // Additional data disk
}

/// Represents the status of a volume during its lifecycle
public enum VolumeStatus: String, Codable, CaseIterable, Sendable {
    case creating = "creating"  // Volume is being created
    case available = "available"  // Volume is ready and not attached
    case attaching = "attaching"  // Volume is being attached to a VM
    case attached = "attached"  // Volume is attached to a VM
    case detaching = "detaching"  // Volume is being detached from a VM
    case resizing = "resizing"  // Volume is being resized
    case snapshotting = "snapshotting"  // Snapshot is being created
    case cloning = "cloning"  // Volume is being cloned
    case deleting = "deleting"  // Volume is being deleted
    case error = "error"  // An error occurred
}

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Volume: Model, @unchecked Sendable {
    static let schema = "volumes"

    /// Upper bound on a caller-requested volume size, in whole gibibytes.
    /// Requests above this are rejected with `400 Bad Request`; the ceiling is
    /// generous (256 TiB) but far below the point where the GiB→bytes
    /// conversion would overflow `Int64`.
    static let maxSizeGB = 262_144

    /// Upper bounds on a caller-requested I/O ceiling (STR-19). Sanity rails
    /// rather than hardware limits: they exist so a typo cannot persist a value
    /// no device could ever reach, which would read as a cap while behaving as
    /// none.
    ///
    /// Zero is *not* accepted at the API boundary even though QEMU spells
    /// "unlimited" that way — see `VolumeController.validateIOLimits`.
    static let maxIOPSTotal: Int64 = 10_000_000
    static let maxBPSTotal: Int64 = 1 << 40  // 1 TiB/s

    @ID(key: .id)
    var id: UUID?

    // Basic metadata
    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var description: String

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    // Project ownership
    @Parent(key: "project_id")
    var project: Project

    /// The deployment environment this volume's bytes are attributed to
    /// (STR-181), resolved from the creating request against its project the way
    /// a VM's is.
    ///
    /// Here for one reason: a resource quota is scoped by `(project,
    /// environment?)` and `QuotaScope.predicate` filters every workload table on
    /// both columns. Without it a volume could not be measured at all, which is
    /// why its bytes were free. Immutable after create, like a VM's.
    @Field(key: "environment")
    var environment: String

    // Volume specifications. `size` is **desired** — normally what the last
    // accepted create or resize asked for. Attaching source-backed storage can
    // raise it to the larger materialized virtual size the agent reported, so
    // quota is admitted before that image enters a VM. The agent's report of
    // what the image actually is lands in `observedSizeBytes` below.
    @Field(key: "size")
    var size: Int64  // Size in bytes

    @Enum(key: "format")
    var format: VolumeFormat

    @Enum(key: "type")
    var volumeType: VolumeType

    // Status tracking. `status` is purely *observed* since STR-148 — the
    // control plane no longer writes a transitional status before dispatching
    // an RPC, because there is no RPC; `ObservedStateApplier` derives it from
    // what the owning agent reports.
    @Enum(key: "status")
    var status: VolumeStatus

    // Desired/observed state split (ADR 0001 stage 5, STR-148), mirroring the
    // VM columns exactly: `desiredStatus` is the goal written by API
    // mutations, `generation` bumps on every desired change, and
    // `observedGeneration` records the last generation the owning agent
    // confirmed converging to.
    @ProtocolEnum(key: "desired_status")
    var desiredStatus: DesiredVolumeStatus

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    /// The virtual size the owning agent last reported the image actually has
    /// (STR-199), as opposed to the desired `size`.
    ///
    /// NULL means **no agent has said** — a volume whose bytes are not on a
    /// host yet, one owned by a pre-v38 agent, or one whose size probe failed.
    /// It never means zero, and `ObservedStateApplier` never writes an agent's
    /// silence through as a clear.
    @OptionalField(key: "observed_size_bytes")
    var observedSizeBytes: Int64?

    // Convergence progress mirrored from the agent's observed-state report.
    // `errorMessage` doubles as `lastError` — one column, because a volume has
    // never had a second error to report and two would only invite them to
    // disagree in the API response.
    @OptionalField(key: "convergence_phase")
    var convergencePhase: String?

    @OptionalField(key: "error_message")
    var errorMessage: String?

    @OptionalField(key: "failed_generation")
    var failedGeneration: Int64?

    /// When the stuck-convergence sweep gives up on this volume's outstanding
    /// mutations and marks it degraded. Written by the mutation path as
    /// `max(existing, now + budget)`; nil means nothing is outstanding.
    @OptionalField(key: "convergence_deadline")
    var convergenceDeadline: Date?

    /// How many times this volume was asked to go back to a snapshot (STR-12).
    /// The agent keeps the last number it finished with the volume's data, so
    /// a restore happens once however often its desired entry is read.
    @Field(key: "restore_generation")
    var restoreGeneration: Int64

    /// The snapshot that `restoreGeneration` asks for, from the request until
    /// the agent reports that number. Nil means no restore is waiting.
    @OptionalField(key: "restore_snapshot_id")
    var restoreSnapshotID: UUID?

    /// Outstanding cleanup participants blocking this volume's removal.
    /// Empty for a live volume; stamped when a `DELETE` marks
    /// `desiredStatus = .absent`, and drained a token at a time until the row
    /// is reaped. See `ResourceFinalizer`.
    @Field(key: "finalizers")
    var finalizers: [String]

    // Placement: the pool whose agents hold this volume's replicas. Nullable
    // at the schema level only; the backfill migration and the create path
    // guarantee it is always set.
    @OptionalParent(key: "pool_id")
    var pool: StoragePool?

    // Where the attachment currently runs (set while attached to a VM).
    // Replaces hypervisor_id's "single owner" role.
    @OptionalField(key: "attached_agent_id")
    var attachedAgentId: String?

    /// Canonical shared-storage descriptor reported by the Ceph reconciler.
    /// Local pools keep per-copy descriptors on `VolumeReplica`; Ceph has no
    /// physical placement row for the control plane to mirror.
    @OptionalField(key: "disk_attachment")
    var diskAttachment: DiskAttachment?

    /// The one Ceph client that executes this volume's lifecycle operations.
    /// This is deliberately not data placement: any reachable site client may
    /// attach the RBD image, and ownership can move without moving bytes.
    @OptionalField(key: "reconciler_agent_id")
    var reconcilerAgentId: String?

    // VM attachment (null when detached)
    @OptionalParent(key: "vm_id")
    var vm: VM?

    @OptionalField(key: "device_name")
    var deviceName: String?  // disk0, disk1, etc.

    @OptionalField(key: "boot_order")
    var bootOrder: Int?

    /// Whether the attachment presents the volume read-only. Persisted since
    /// STR-148: it used to be passed straight to the attach RPC and forgotten,
    /// so nothing could re-derive the attachment after the fact — which a
    /// level-triggered desired entry has to do on every sync.
    @Field(key: "readonly")
    var readonly: Bool

    // Absolute per-volume I/O ceilings (STR-19). The requested pair is desired
    // state and travels on the sync; the applied pair is the agent's echo of
    // what it actually put in place.
    //
    // Two pairs rather than one column plus a boolean because a capability gate
    // proves only that the backend can enforce limits, not that it did. NULL on
    // the applied pair means *the agent said nothing* — never that the caps were
    // cleared. A current read-back echo is required for attached convergence.

    @OptionalField(key: "iops_total")
    var iopsTotal: Int64?

    @OptionalField(key: "bps_total")
    var bpsTotal: Int64?

    @OptionalField(key: "applied_iops_total")
    var appliedIOPSTotal: Int64?

    @OptionalField(key: "applied_bps_total")
    var appliedBPSTotal: Int64?

    /// Requested QEMU host-cache behavior. Conservative remains the database
    /// default until the benchmark gate in STR-269 is satisfied.
    @ProtocolEnum(key: "block_mode")
    var blockMode: VolumeBlockMode

    /// Exact policy last reported by the realizing agent. JSON keeps the
    /// applied shape extensible without turning every QEMU attribute into an
    /// unrelated nullable column.
    @OptionalField(key: "applied_block_policy")
    var appliedBlockPolicy: AppliedBlockDevicePolicy?

    /// The FK was cleared after creation. Absence of a source now means
    /// that the original bytes are unavailable, never a blank create.
    @Field(key: "create_source_lost")
    var createSourceLost: Bool

    /// Pin the specific artifact whose virtual size was admitted. An image
    /// can acquire a different artifact under the same image ID.
    @OptionalField(key: "create_artifact_id")
    var createArtifactID: UUID?

    @OptionalParent(key: "source_image_id")
    var sourceImage: Image?

    @OptionalParent(key: "source_volume_id")
    var sourceVolume: Volume?

    /// The exported snapshot that this volume was made from (STR-12). It says
    /// where the data came from and stays when the snapshot is gone.
    @OptionalField(key: "source_snapshot_id")
    var sourceSnapshotID: UUID?

    /// The files to make the volume from, until it has its data. They can't be
    /// deleted before that.
    @OptionalField(key: "source_export_id")
    var sourceExportID: UUID?

    // Attribution, not ownership (STR-297): survives its creator, nulled when
    // the user row goes. Durable attribution lives in `resource_events`.
    @OptionalParent(key: "created_by_id")
    var createdBy: User?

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
        projectID: UUID,
        environment: String,
        size: Int64,
        format: VolumeFormat = .qcow2,
        volumeType: VolumeType = .data,
        status: VolumeStatus = .creating,
        createdByID: UUID?,
        poolID: UUID? = nil,
        diskAttachment: DiskAttachment? = nil,
        reconcilerAgentId: String? = nil,
        sourceImageID: UUID? = nil,
        sourceVolumeID: UUID? = nil,
        blockMode: VolumeBlockMode = .conservative
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.$project.id = projectID
        self.environment = environment
        self.size = size
        self.format = format
        self.volumeType = volumeType
        self.status = status
        self.desiredStatus = .present
        self.generation = 0
        self.observedGeneration = 0
        self.restoreGeneration = 0
        self.readonly = false
        self.finalizers = []
        self.labels = [:]
        self.annotations = [:]
        self.$createdBy.id = createdByID
        self.$pool.id = poolID
        self.diskAttachment = diskAttachment
        self.reconcilerAgentId = reconcilerAgentId
        self.createSourceLost = false
        self.blockMode = blockMode
        if let sourceImageID = sourceImageID {
            self.$sourceImage.id = sourceImageID
        }
        if let sourceVolumeID = sourceVolumeID {
            self.$sourceVolume.id = sourceVolumeID
        }
    }
}

extension Volume: Content {}

// MARK: - Computed Properties

extension Volume {
    var sizeGB: Double {
        return Double(size) / 1024.0 / 1024.0 / 1024.0
    }

    /// Records a new desired state in memory. The owning mutation service
    /// advances the generation in SQL before saving it.
    func setDesiredStatus(_ newDesired: DesiredVolumeStatus) {
        desiredStatus = newDesired
    }

    /// Asks the agent to put the volume's data back to this snapshot, once.
    /// `ResourceMutation` advances `generation`.
    func requestRestore(snapshotID: UUID) {
        restoreGeneration += 1
        restoreSnapshotID = snapshotID
    }

    /// The agent has confirmed the current generation and the volume is sitting
    /// at a resting status — nothing is mid-write, so its bytes can be read.
    ///
    /// This is what `isConverged` was before STR-191, and it is deliberately
    /// *not* `isConverged` any more: that predicate now also excludes a failure
    /// recorded at the current generation, which is the wrong question for the
    /// verbs below. `applyObservedVolumeState` derives `.creating` for absent
    /// bytes and `.error` for absent bytes with an error, so a torn or
    /// half-written volume can never reach a resting status — the status clause
    /// alone already says everything a reader needs.
    ///
    /// **This is the predicate a future relaxation may move; `desiredSatisfied`
    /// is not.** They are the same question today, and stating that by
    /// delegation rather than by repeating the clauses is the point: a
    /// live-snapshot path (issue #747) relaxing what the *reading verbs* accept
    /// has to break this delegation to do it, which is a visible edit here
    /// rather than a silent loosening of what every volume in the fleet reports
    /// as converged.
    var bytesAtRest: Bool {
        observedGeneration >= generation && desiredSatisfied
    }

    /// Whether this volume is on its way out — a `DELETE` has been accepted and
    /// the row survives only until its finalizers drain.
    var isTerminating: Bool {
        desiredStatus == .absent
    }

    // The guards below are expressed against *desired* attachment rather than
    // observed status, which is what makes them stable under a level-triggered
    // loop: the answer to "can this be attached?" must not flip while an agent
    // is mid-convergence. The transitional escape hatches issue #644 added are
    // gone with the transitional statuses that made them necessary.

    var canAttach: Bool {
        return $vm.id == nil && desiredStatus == .present
    }

    var canDetach: Bool {
        return $vm.id != nil
    }

    /// Resize is grow-only, and no longer detach-only (STR-19).
    ///
    /// The old rule refused an attached volume because the only path the agent
    /// had was `qemu-img resize`, which the image lock refuses on a file a
    /// running hypervisor holds open. Choosing between that and an online grow
    /// is the *agent's* call — only it knows whether a process holds the image —
    /// so the API stops pre-judging it and lets the desired size converge.
    ///
    /// What stays refused is a **shrink**, at both ends: the endpoint answers
    /// `400` and the agent answers a permanent convergence failure, because
    /// truncating a guest's filesystem is not something a retry makes safe.
    /// That single grow-only rule is also what refuses an *attached* shrink, so
    /// there is no separate guard for it.
    ///
    /// Two caveats that belong to the caller, not to this predicate. No agent
    /// has an online grow path yet, so a volume attached to a *running* guest
    /// is accepted here and then refused by the agent — which is the decision
    /// working, not a gap: growing an image a live guest holds open would
    /// corrupt it on any pool whose file locking is unreliable. A volume
    /// attached to a stopped VM grows normally. And growing the block device
    /// never grows what is on it: guest-side rescan and filesystem expansion
    /// stay the user's job.
    var canResize: Bool {
        return desiredStatus == .present
    }

    /// Whether a snapshot can be taken, which depends on the volume's pool.
    ///
    /// In a Ceph pool, `rbd snap create` freezes one moment even while a guest
    /// writes the volume (STR-12). In a local pool a snapshot is a full,
    /// independent copy (STR-375), and a copy read while a guest writes the
    /// volume is torn. Unlike a clone, capture does not hold the VM's lane, so
    /// nothing would stop the VM starting mid-copy: an attached local volume
    /// stays refused.
    func canSnapshot(in mode: StoragePoolMode) -> Bool {
        desiredStatus == .present && bytesAtRest && (mode == .ceph || $vm.id == nil)
    }

    /// Whether a clone can be made. A local clone also needs the source's VM
    /// stopped, which `VolumeController.requireReadableCloneSource` checks.
    ///
    /// Cloning and snapshotting both read the source's bytes, so both keep a
    /// `bytesAtRest` requirement even though the other guards dropped theirs.
    /// This is the one place a mutex is genuinely load-bearing rather than
    /// incidental: copying a volume whose create is still writing it yields a
    /// torn image, and unlike a resize it cannot be re-driven into correctness.
    ///
    /// `bytesAtRest` rather than `isConverged` (STR-191). A resize that fails
    /// leaves `failedGeneration == generation` with nothing to clear it —
    /// `resolveForStuckOperation` bumps the generation only for a failed attach
    /// — so gating on convergence would make such a volume permanently
    /// un-snapshottable and un-clonable with no escape the user could find. It
    /// would also be answering the wrong question: a failed *change* does not
    /// tear the bytes, and a copy of the pre-resize volume is a perfectly good
    /// point-in-time copy.
    var canClone: Bool {
        return desiredStatus == .present && bytesAtRest
    }

    /// Whether the volume's data can be put back to a snapshot. Unlike a clone
    /// this replaces the data, so a volume whose last change failed qualifies:
    /// that includes a failed restore, which only another one can repair.
    var canRestore: Bool {
        return desiredStatus == .present && (status == .available || status == .attached)
    }

    /// A volume is deletable unless it is attached to a VM (detach it first).
    ///
    /// Every other state is fair game, including a create that never finished:
    /// deletion is level-triggered and the agent's teardown is idempotent, so
    /// re-issuing it is always safe. Under the old imperative path this needed
    /// issue #644's explicit escape hatches for each transitional status; with
    /// desired state there are no transitional statuses to be stranded in.
    var canDelete: Bool {
        return $vm.id == nil
    }

    /// The ceilings asked for, as the sync carries them. Normalized, so an
    /// all-null pair travels as an absent field — see `VolumeIOLimits` for why
    /// the desired side must and the observed side must not.
    var ioLimits: VolumeIOLimits? {
        .normalized(iopsTotal: iopsTotal, bpsTotal: bpsTotal)
    }

    /// The ceilings the owning agent last read back from its backend.
    ///
    /// The wire distinguishes "said nothing" (nil) from "applied, and the
    /// answer is uncapped" (present but empty); these two columns cannot, and
    /// deliberately do not try. Both readings of a null pair answer the only
    /// question a caller asks — *are my requested caps in effect?* — with "no",
    /// so a third column to tell them apart would carry no decision.
    ///
    /// Where the distinction *is* load-bearing is one layer up, in
    /// `ObservedStateApplier`: a nil echo must leave these columns alone rather
    /// than clear them, or an agent that has never heard of ceilings has its
    /// silence recorded as "the caps were removed".
    var appliedIOLimits: VolumeIOLimits? {
        guard appliedIOPSTotal != nil || appliedBPSTotal != nil else { return nil }
        return VolumeIOLimits(iopsTotal: appliedIOPSTotal, bpsTotal: appliedBPSTotal)
    }
}

// MARK: - Request/Response DTOs

struct CreateVolumeRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String?
    /// Required by project resolution; optional at decode time so the API can
    /// return a useful error.
    let projectId: UUID?
    /// Which of the project's environments the volume's bytes are charged to
    /// (STR-181). Omitted takes the project's default, exactly as VM and sandbox
    /// create do.
    let environment: String?
    /// Omit for the seeded default local pool; existing clients retain exactly
    /// their historical placement behavior.
    let poolId: UUID?
    let sizeGB: Int  // Size in GB for user convenience
    let format: String?  // "qcow2" or "raw", defaults to qcow2
    let volumeType: String?  // "boot" or "data", defaults to data
    let sourceImageId: UUID?  // Create volume from image
    /// Create the volume from an exported snapshot of the same project, in any
    /// pool.
    let sourceSnapshotId: UUID?
    /// Absolute I/O ceilings (STR-19). Omit for uncapped.
    let iopsTotal: Int64?
    let bpsTotal: Int64?
    let blockMode: VolumeBlockMode?
    /// Omitted for a volume made from a snapshot takes the snapshot's.
    let labels: [String: String]?
    let annotations: [String: String]?

    init(
        name: String, description: String?, projectId: UUID?, environment: String?,
        sizeGB: Int, format: String?, volumeType: String?, sourceImageId: UUID?,
        iopsTotal: Int64?, bpsTotal: Int64?, poolId: UUID? = nil,
        blockMode: VolumeBlockMode? = nil, sourceSnapshotId: UUID? = nil,
        labels: [String: String]? = nil, annotations: [String: String]? = nil
    ) {
        self.name = name
        self.description = description
        self.projectId = projectId
        self.sourceSnapshotId = sourceSnapshotId
        self.environment = environment
        self.poolId = poolId
        self.sizeGB = sizeGB
        self.format = format
        self.volumeType = volumeType
        self.sourceImageId = sourceImageId
        self.iopsTotal = iopsTotal
        self.bpsTotal = bpsTotal
        self.blockMode = blockMode
        self.labels = labels
        self.annotations = annotations
    }

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct UpdateVolumeRequest: Content, ValidatedRequestBody {
    var name: String?
    let description: String?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct AttachVolumeRequest: Content {
    let vmId: UUID
    let deviceName: String?  // e.g., "disk1", auto-generated if not provided
    let bootOrder: Int?  // Boot priority (lower = higher priority)
    let readonly: Bool?  // Mount as read-only
    /// Optional attachment-time override of the volume's requested QEMU cache
    /// policy. Omission preserves the volume's existing preference.
    let blockMode: VolumeBlockMode?

    init(
        vmId: UUID, deviceName: String?, bootOrder: Int?, readonly: Bool?,
        blockMode: VolumeBlockMode? = nil
    ) {
        self.vmId = vmId
        self.deviceName = deviceName
        self.bootOrder = bootOrder
        self.readonly = readonly
        self.blockMode = blockMode
    }
}

struct ResizeVolumeRequest: Content {
    let sizeGB: Int  // New size in GB (must be larger than current)
}

/// A **full replacement** of a volume's I/O ceilings (STR-19): omitting a field
/// clears that cap.
///
/// Replacing rather than patching because Swift's synthesized decoding cannot
/// tell an absent key from an explicit null, so a partial-update shape would
/// have no way to express "remove this cap" at all — and an endpoint that
/// silently cannot clear is worse than one that clears by omission, which at
/// least does what it says.
struct SetVolumeIOLimitsRequest: Content {
    let iopsTotal: Int64?
    let bpsTotal: Int64?
}

struct CloneVolumeRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String?
    /// Omitted takes the source volume's.
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct VolumeResponse: Content {
    let id: UUID?
    let name: String
    let description: String
    let labels: [String: String]
    let annotations: [String: String]
    let projectId: UUID?
    /// The project environment this volume's bytes are charged to (STR-181).
    let environment: String
    /// The desired size. Normally this is the last create or resize the API
    /// accepted. Before a source-backed volume enters a VM, attachment can
    /// raise it to the larger materialized virtual size reported by the agent.
    /// A resize answers `202` and converges, so this otherwise moves the moment
    /// the mutation is accepted, well before any bytes do.
    let size: Int64
    let sizeFormatted: String
    /// The size the owning agent reports the image **actually has** (STR-199).
    ///
    /// Null means no agent has said — the bytes are not on a host yet, or the
    /// agent predates wire v38. Where it disagrees with `size`, either a grow is
    /// outstanding or a source-backed volume has materialized larger than its
    /// request but has not yet been attached. `conditions` says whether an
    /// accepted grow is in flight or degraded: a grow refused because the
    /// volume's guest is running holds this at the old size for as long as the
    /// guest keeps running. Reporting only `size` is how a refused grow read as
    /// a completed one.
    let observedSize: Int64?
    let observedSizeFormatted: String?
    let format: VolumeFormat
    let volumeType: VolumeType
    let status: VolumeStatus
    let errorMessage: String?
    let poolId: UUID?
    /// The pool's mode. In a `ceph` pool, a volume can be snapshotted and cloned
    /// while a guest uses it. Null when the volume has no pool.
    let poolMode: StoragePoolMode?
    let attachedAgentId: String?
    /// Physical copies and their agent-owned paths. Placement/path is no longer
    /// flattened onto the logical volume row.
    let replicas: [VolumeReplicaResponse]
    let vmId: UUID?
    let deviceName: String?
    let bootOrder: Int?
    let readonly: Bool
    /// The client-facing answer to "is my mutation done?" (ADR 0001 stage 1),
    /// derived on read from the generation pair and the agent's report. Volumes
    /// join the same 202-and-converge flow as VMs in STR-148, so this is what
    /// clients poll rather than the status string.
    let conditions: ResourceConditions
    /// The I/O ceilings asked for (STR-19); null when uncapped.
    let ioLimits: VolumeIOLimits?
    /// The ceilings the owning agent reports it has actually applied. Null
    /// means they are **not in effect** — either the agent has not reported, or
    /// it reported no caps. When `ioLimits` is non-null, convergence requires
    /// this echo to match it exactly.
    let appliedIOLimits: VolumeIOLimits?
    /// Requested cache policy and the exact policy the agent reports applying.
    let blockMode: VolumeBlockMode
    let appliedBlockPolicy: AppliedBlockDevicePolicy?
    let sourceImageId: UUID?
    let sourceVolumeId: UUID?
    /// The exported snapshot that the volume was made from. It may be gone.
    let sourceSnapshotId: UUID?
    let createdById: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    init(from volume: Volume, replicas: [VolumeReplica] = [], poolMode: StoragePoolMode? = nil) {
        self.id = volume.id
        self.name = volume.name
        self.description = volume.description
        self.labels = volume.labels
        self.annotations = volume.annotations
        self.projectId = volume.$project.id
        self.environment = volume.environment
        self.size = volume.size
        self.sizeFormatted = volume.size.formattedByteSize
        self.observedSize = volume.observedSizeBytes
        self.observedSizeFormatted = volume.observedSizeBytes?.formattedByteSize
        self.format = volume.format
        self.volumeType = volume.volumeType
        self.status = volume.status
        self.errorMessage = volume.errorMessage
        self.poolId = volume.$pool.id
        self.poolMode = poolMode
        self.attachedAgentId = volume.attachedAgentId
        self.replicas = replicas.map(VolumeReplicaResponse.init(from:))
        self.vmId = volume.$vm.id
        self.deviceName = volume.deviceName
        self.bootOrder = volume.bootOrder
        self.readonly = volume.readonly
        self.conditions = volume.conditions
        self.ioLimits = volume.ioLimits
        self.appliedIOLimits = volume.appliedIOLimits
        self.blockMode = volume.blockMode
        self.appliedBlockPolicy = volume.appliedBlockPolicy
        self.sourceImageId = volume.$sourceImage.id
        self.sourceVolumeId = volume.$sourceVolume.id
        self.sourceSnapshotId = volume.sourceSnapshotID
        self.createdById = volume.$createdBy.id
        self.createdAt = volume.createdAt
        self.updatedAt = volume.updatedAt
    }
}

struct VolumeReplicaResponse: Content {
    let id: UUID?
    let agentId: String
    let diskAttachment: DiskAttachment?
    let state: VolumeReplicaState
    let generation: Int64

    init(from replica: VolumeReplica) {
        id = replica.id
        agentId = replica.agentId
        diskAttachment = replica.diskAttachment
        state = replica.state
        generation = replica.generation
    }
}
