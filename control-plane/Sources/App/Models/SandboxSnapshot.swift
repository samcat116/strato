import Fluent
import Foundation
import StratoShared
import Vapor

/// Lifecycle of a sandbox snapshot (issue #426).
///
/// Purely *observed* since STR-150, like `VolumeStatus` after STR-148: the
/// control plane no longer writes a transitional status before dispatching an
/// RPC, because there is no RPC. `ObservedStateApplier` derives this from what
/// the owning agent reports about the artifacts.
enum SandboxSnapshotStatus: String, Codable, CaseIterable, Sendable {
    case creating
    case ready
    case deleting
    case error
}

/// A checkpoint of a sandbox (issue #426): guest memory + VMM state captured
/// via the Firecracker snapshot API, plus a consistent copy of the rootfs
/// taken while the guest was paused. Firecracker snapshots are tied to the
/// Firecracker version, host CPU, and device topology they were taken with,
/// so the row records those compatibility constraints alongside placement.
///
/// Artifacts live in agent-owned storage beside the sandbox, so restore and
/// fork placement stay pinned to `agentId`. A snapshot can restore its source
/// in place or seed a new sandbox identity (issue #427); off-node export and
/// cross-agent restore remain issue #428.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class SandboxSnapshot: Model, @unchecked Sendable {
    static let schema = "sandbox_snapshots"

    @ID(key: .id)
    var id: UUID?

    /// Optional operator label; defaults to a timestamp-derived name.
    @Field(key: "name")
    var name: String

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    @Parent(key: "sandbox_id")
    var sandbox: Sandbox

    /// Project ownership, denormalized from the sandbox for querying and
    /// quota scoping (the volume-snapshot pattern).
    @Parent(key: "project_id")
    var project: Project

    /// The sandbox's environment at snapshot time, denormalized so quota
    /// resync can scope snapshot storage without joining sandboxes.
    @Field(key: "environment")
    var environment: String

    @Enum(key: "status")
    var status: SandboxSnapshotStatus

    /// Total artifact footprint (memory + vmstate + rootfs copy) in bytes.
    /// Written at admission with the quota estimate (the sandbox's guest
    /// memory — the memory file dominates), then overwritten with the actual
    /// sizes the agent reports. Quota resync sums this column for storage
    /// accounting.
    @OptionalField(key: "size")
    var size: Int64?

    /// What an export carries, when that is more than `size` because the disk
    /// is sparse on its host. Nil means the same as `size`.
    @OptionalField(key: "export_size")
    var exportSize: Int64?

    /// The agent holding the artifacts. Restore placement is pinned here in
    /// v1. Recorded at creation from the sandbox's placement.
    @OptionalField(key: "agent_id")
    var agentId: String?

    /// The agent-owned directory holding the artifacts, as reported back.
    @OptionalField(key: "storage_path")
    var storagePath: String?

    // Compatibility constraints a restore must match.
    @OptionalField(key: "firecracker_version")
    var firecrackerVersion: String?

    @OptionalField(key: "architecture")
    var architecture: String?

    /// Guest init version frozen into memory. Nil means legacy/unknown and is
    /// retained only for inventory/deletion; restore and fork reject it.
    @OptionalField(key: "guest_control_protocol_version")
    var guestControlProtocolVersion: Int?

    /// Version of the jailed, chroot-relative artifact layout required for a
    /// fork. Nil preserves legacy/unjailed checkpoints for in-place restore.
    @OptionalField(key: "fork_layout_version")
    var forkLayoutVersion: Int?

    /// Latest expiry of any identity credential the guest had been handed when
    /// it was captured, as the agent reported it (STR-382). Its private key may
    /// be in the checkpointed memory, so forks wait for this instant to pass.
    /// The Unix epoch means none was held; nil means no record. See
    /// `forkCredentialFence(at:)`.
    @OptionalField(key: "guest_credential_not_after")
    var guestCredentialNotAfter: Date?

    /// Firecracker CPU template the checkpointed guest booted with (issue
    /// #428), agent-reported at creation. Nil means passthrough: the snapshot
    /// only restores on hosts whose CPU model equals `sourceCPUModel`.
    @OptionalField(key: "cpu_template")
    var cpuTemplate: String?

    /// CPU model string of the host the snapshot was taken on (from the
    /// agent's registration host info), recorded so an un-templated snapshot
    /// can be matched against a restore target's identical CPU. Nil when the
    /// source agent never reported host info — then only a templated snapshot
    /// is mobile.
    @OptionalField(key: "source_cpu_model")
    var sourceCPUModel: String?

    /// When the artifacts were last fully exported to control-plane object
    /// storage (issue #428). Nil means agent-local only: restore and fork
    /// stay pinned to `agentId`.
    @Timestamp(key: "exported_at", on: .none)
    var exportedAt: Date?

    /// Integrity record of the exported copy, one entry per artifact kind,
    /// written by the artifact upload route as each stream lands (sizes and
    /// SHA-256 are computed control-plane-side, never agent-supplied). The
    /// export operation only stamps `exportedAt` once every kind is present.
    @OptionalField(key: "exported_artifacts")
    var exportedArtifacts: [SandboxSnapshotExportedArtifact]?

    @OptionalField(key: "error_message")
    var errorMessage: String?

    // Desired/observed state split (ADR 0001 stage 8, STR-150).
    @ProtocolEnum(key: "desired_status")
    var desiredStatus: DesiredSnapshotStatus

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    @OptionalField(key: "convergence_phase")
    var convergencePhase: String?

    @OptionalField(key: "failed_generation")
    var failedGeneration: Int64?

    @OptionalField(key: "convergence_deadline")
    var convergenceDeadline: Date?

    @Field(key: "finalizers")
    var finalizers: [String]

    /// Whether an exported copy in object storage is *wanted* (STR-150).
    ///
    /// Export used to be an imperative verb; it is a placement fact now — "this
    /// snapshot should also exist off-node" — carried to the agent on the
    /// desired entry and confirmed by `exportedAt` below. Sticky on purpose: a
    /// re-export after the agent's copy was lost is the same desire restated,
    /// not a new one.
    @Field(key: "export_desired")
    var exportDesired: Bool

    /// How the guest proceeds once the checkpoint is captured: resume, or stay
    /// stopped (checkpoint-and-stop).
    ///
    /// Persisted, not derived from the request, because it is a *create
    /// strategy* the agent reads off the desired entry — and a desired entry is
    /// re-assembled on every sync, including ones long after the request that
    /// made it. A capture still pending across a control-plane restart would
    /// otherwise silently become a resume.
    ///
    /// Read only while the artifact is absent from the host, which is what makes
    /// it safe for a replayed sync to carry: it can never re-pause a guest whose
    /// checkpoint already exists. The sandbox's own `desiredStatus` carries the
    /// lasting half of "and stop", written in the same transaction.
    @ProtocolEnum(key: "capture_mode")
    var captureMode: SandboxSnapshotMode

    /// When the retention sweep marks this snapshot `.absent`, or nil to keep
    /// it until someone deletes it (`SnapshotRetention`).
    @OptionalField(key: "expires_at")
    var expiresAt: Date?

    // Attribution, not ownership (STR-297): nulled when the creator is deleted.
    @OptionalParent(key: "created_by_id")
    var createdBy: User?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        sandboxID: UUID,
        projectID: UUID,
        environment: String,
        agentId: String?,
        captureMode: SandboxSnapshotMode = .resume,
        expiresAt: Date? = nil,
        createdByID: UUID?
    ) {
        self.id = id
        self.name = name
        self.$sandbox.id = sandboxID
        self.$project.id = projectID
        self.environment = environment
        self.status = .creating
        self.agentId = agentId
        self.desiredStatus = .present
        self.generation = 1
        self.observedGeneration = 0
        self.finalizers = []
        self.labels = [:]
        self.annotations = [:]
        self.exportDesired = false
        self.captureMode = captureMode
        self.expiresAt = expiresAt
        self.$createdBy.id = createdByID
    }
}

extension SandboxSnapshot: Content {}

/// One artifact of the exported copy in object storage: what landed under the
/// snapshot's object prefix and what any later download must verify to.
struct SandboxSnapshotExportedArtifact: Codable, Equatable, Sendable {
    let kind: SandboxSnapshotArtifactKind
    let sizeBytes: Int64
    /// Lowercase hex SHA-256 of the stored bytes.
    let sha256: String
}

extension SandboxSnapshot {
    var isReady: Bool { status == .ready && desiredStatus == .present }

    var canRestore: Bool { isReady }

    /// Deletable in any state, for `VMSnapshot.canDelete`'s reason: deletion is
    /// level-triggered and the agent's teardown is idempotent, so re-issuing it
    /// is always safe. (The lineage guard in `SandboxSnapshotController` still
    /// refuses a snapshot with live forks — that is a data-dependency rule, not
    /// a lifecycle one.)
    var canDelete: Bool { true }

    /// Whether a complete exported copy exists in object storage: the export
    /// completed (`exportedAt`) and every artifact kind has an integrity
    /// record to hand to a downloading agent.
    var isExported: Bool {
        guard exportedAt != nil, let exportedArtifacts else { return false }
        let kinds = Set(exportedArtifacts.map(\.kind))
        return SandboxSnapshotArtifactKind.knownCases.allSatisfy { kinds.contains($0) }
    }

    func exportedArtifact(for kind: SandboxSnapshotArtifactKind) -> SandboxSnapshotExportedArtifact? {
        exportedArtifacts?.first { $0.kind == kind }
    }
}

// MARK: - Fork credential fence (STR-382)

extension SandboxSnapshot {
    /// Whether a fork of this checkpoint could still act as its source.
    enum ForkCredentialFence: Equatable {
        /// Nothing in the checkpoint can authenticate as the source any more.
        case open
        /// The guest held a credential that stays valid through this instant.
        case closed(notAfter: Date)
        /// The guest could have held one, and nobody recorded whether it did.
        case unrecorded
    }

    /// A fork is a new principal (STR-173), but its memory is a copy of the
    /// source's, private keys included. SVIDs cannot be revoked one by one, so
    /// the fork has to wait until every credential the guest was handed has
    /// expired. A restore in place needs no fence: it is the same principal.
    ///
    /// `notAfter` itself is still inside an X.509 validity period, hence the
    /// strict comparison.
    func forkCredentialFence(at instant: Date) -> ForkCredentialFence {
        if let guestCredentialNotAfter {
            return instant > guestCredentialNotAfter ? .open : .closed(notAfter: guestCredentialNotAfter)
        }
        // An unknown guest version is treated as one that could have held a
        // credential. Fork admission refuses those on their own terms first.
        let couldHoldCredential =
            guestControlProtocolVersion.map(SandboxGuestControlProtocol.canHoldIdentityCredential) ?? true
        return couldHoldCredential ? .unrecorded : .open
    }

    /// Something that puts the checkpointed memory in front of someone other
    /// than the source sandbox, as it reads in a refusal.
    enum CredentialFencedUse: String {
        case forked
        case downloaded
    }

    /// Refuses a use the fence has not cleared. A closed fence is a `409` that
    /// says when to retry; an unrecorded one never clears, so it does not.
    func requireCredentialFenceOpen(at instant: Date, toBe use: CredentialFencedUse) throws {
        switch forkCredentialFence(at: instant) {
        case .open:
            return
        case .closed(let notAfter):
            let retryAfter = Int(notAfter.timeIntervalSince(instant).rounded(.down)) + 1
            throw Abort(
                .conflict,
                headers: ["Retry-After": String(retryAfter)],
                reason:
                    "Snapshot's memory may hold the source sandbox's identity credential, which is valid until "
                    + "\(notAfter.formatted(.iso8601)); it cannot be \(use.rawValue) until that has expired. "
                    + "Restoring it in place is unaffected.")
        case .unrecorded:
            throw Abort(
                .conflict,
                reason:
                    "Snapshot has no record of whether its guest held an identity credential, so it cannot be "
                    + "\(use.rawValue). Take a new snapshot of the source sandbox and use that; restoring this "
                    + "one in place is unaffected.")
        }
    }
}

// MARK: - Conditions and convergence (STR-150)

extension SandboxSnapshot: ConvergenceObservable {
    var lastError: String? {
        get { errorMessage }
        set { errorMessage = newValue }
    }
}

extension SandboxSnapshot: SnapshotArtifactResource {
    static var artifactKind: SnapshotArtifactKind { .sandboxSnapshot }
    static var iamNodeType: IAMNodeType { .sandboxSnapshot }
    static var operationResourceKind: OperationResourceKind { .sandboxSnapshot }

    var projectID: UUID { $project.id }
    var parentID: UUID { $sandbox.id }
    var isPresentOnAgent: Bool { status == .ready }

    /// `isExported` rather than the agent's own `exported` flag, deliberately:
    /// the agent's says it finished uploading, while this says the control
    /// plane holds an integrity record for every artifact — computed from bytes
    /// it hashed itself as they landed, never from anything the agent claimed.
    var exportSatisfied: Bool { !exportDesired || isExported }

    var storageQuotaScope: (projectID: UUID, environment: String)? {
        ($project.id, environment)
    }

    static func overdueForConvergence(
        at instant: ClusterInstant, on db: any Database
    ) async throws -> [SandboxSnapshot] {
        try await SandboxSnapshot.query(on: db).filter(\.$convergenceDeadline <= instant.date).all()
    }

    static func placed(onAgent agentId: String, on db: any Database) async throws -> [SandboxSnapshot] {
        try await SandboxSnapshot.query(on: db).filter(\.$agentId == agentId).all()
    }

    static func expired(at instant: ClusterInstant, on db: any Database) async throws -> [SandboxSnapshot] {
        try await SandboxSnapshot.query(on: db)
            .filter(\.$expiresAt <= instant.date)
            .filter(\.$desiredStatus != DesiredSnapshotStatus.absent)
            .all()
    }

    static func terminating(on db: any Database) async throws -> [SandboxSnapshot] {
        try await SandboxSnapshot.query(on: db)
            .filter(\.$desiredStatus == DesiredSnapshotStatus.absent)
            .all()
    }

    func adoptReconciliationState(from committed: SandboxSnapshot) {
        adoptConvergenceBookkeeping(from: committed)
        status = committed.status
        desiredStatus = committed.desiredStatus
        agentId = committed.agentId
        size = committed.size
        exportSize = committed.exportSize
        storagePath = committed.storagePath
        firecrackerVersion = committed.firecrackerVersion
        architecture = committed.architecture
        guestControlProtocolVersion = committed.guestControlProtocolVersion
        forkLayoutVersion = committed.forkLayoutVersion
        guestCredentialNotAfter = committed.guestCredentialNotAfter
        cpuTemplate = committed.cpuTemplate
        sourceCPUModel = committed.sourceCPUModel
        captureMode = committed.captureMode
        exportDesired = committed.exportDesired
        exportedAt = committed.exportedAt
        exportedArtifacts = committed.exportedArtifacts
        expiresAt = committed.expiresAt
    }

    @discardableResult
    func applyCapturedFacts(_ facts: ObservedSnapshotFacts) -> Bool {
        var changed = false
        if facts.hasSizeBytes, size != facts.sizeBytes {
            size = facts.sizeBytes
            changed = true
        }
        if facts.hasExportSizeBytes, exportSize != facts.exportSizeBytes {
            exportSize = facts.exportSizeBytes
            changed = true
        }
        if facts.hasStoragePath, storagePath != facts.storagePath {
            storagePath = facts.storagePath
            changed = true
        }
        if facts.hasFirecrackerVersion, firecrackerVersion != facts.firecrackerVersion {
            firecrackerVersion = facts.firecrackerVersion
            changed = true
        }
        if facts.hasArchitecture, self.architecture != facts.architecture.protocolValue {
            self.architecture = facts.architecture.protocolValue
            changed = true
        }
        if facts.hasGuestControlProtocolVersion,
            guestControlProtocolVersion != Int(facts.guestControlProtocolVersion)
        {
            guestControlProtocolVersion = Int(facts.guestControlProtocolVersion)
            changed = true
        }
        if facts.hasForkLayoutVersion, forkLayoutVersion != Int(facts.forkLayoutVersion) {
            forkLayoutVersion = Int(facts.forkLayoutVersion)
            changed = true
        }
        if facts.hasCpuTemplate, cpuTemplate != facts.cpuTemplate {
            cpuTemplate = facts.cpuTemplate
            changed = true
        }
        // Only ever forward: a later report cannot make a key already in the
        // checkpoint expire sooner.
        if facts.hasGuestCredentialNotAfter {
            let reported = facts.guestCredentialNotAfter.date
            if guestCredentialNotAfter.map({ $0 < reported }) ?? true {
                guestCredentialNotAfter = reported
                changed = true
            }
        }
        return changed
    }

    /// The agent's export report is deliberately **not** mirrored onto the row.
    ///
    /// "I uploaded" and "the control plane holds a complete, hashed copy" are
    /// different claims, and only the second may authorize a cross-agent
    /// restore. `exportedAt` is stamped by the artifact upload route, on the PUT
    /// that completes the set, from bytes it hashed itself.
    ///
    /// Nothing is lost by ignoring the agent's half: what keeps a re-driven sync
    /// from re-uploading an archive that already landed is the agent's own
    /// durable `SnapshotRecord.exported`, which never leaves the host.
    @discardableResult
    func applyExported(_ exported: Bool) -> Bool { false }

    @discardableResult
    func applyObservedPresence(present: Bool, failed: Bool) -> Bool {
        let derived: SandboxSnapshotStatus =
            present ? .ready : (failed ? .error : (desiredStatus == .absent ? .deleting : .creating))
        guard status != derived else { return false }
        status = derived
        return true
    }
}

// MARK: - Request/Response DTOs

struct CreateSandboxSnapshotRequest: Content, ValidatedRequestBody {
    var name: String?
    /// `true` checkpoints-and-stops: the sandbox converges to `stopped` after
    /// the snapshot instead of resuming. Defaults to `false` (resume).
    let stop: Bool?
    /// Opt into durable VMM suspension after the user snapshot is captured.
    var suspend: Bool? = nil
    /// How long to keep the snapshot, in seconds. Omitted uses the fleet
    /// default (`SNAPSHOT_DEFAULT_TTL_SECONDS`, unset by default); `0` keeps it
    /// until someone deletes it, overriding that default.
    let ttlSeconds: Int?
    /// Omitted takes those of what the snapshot is of.
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct SandboxSnapshotResponse: Content {
    let id: UUID?
    let name: String
    let labels: [String: String]
    let annotations: [String: String]
    let sandboxId: UUID?
    let projectId: UUID?
    let status: SandboxSnapshotStatus
    let size: Int64?
    let agentId: String?
    let firecrackerVersion: String?
    let architecture: String?
    let guestControlProtocolVersion: Int?
    let forkLayoutVersion: Int?
    let cpuTemplate: String?
    /// Whether an exported copy is wanted (STR-150). `exportedAt` is when one
    /// last completed; the pair is the desired/observed split for mobility.
    let exportDesired: Bool
    /// When the artifacts were last fully exported to object storage; nil for
    /// an agent-local snapshot (issue #428).
    let exportedAt: Date?
    let errorMessage: String?
    /// When retention will delete this snapshot; nil means it is kept until
    /// someone deletes it.
    let expiresAt: Date?
    /// What clients poll instead of `status` (ADR 0001 stage 1, STR-150).
    let conditions: ResourceConditions
    let createdById: UUID?
    let createdAt: Date?

    init(from snapshot: SandboxSnapshot) {
        self.id = snapshot.id
        self.name = snapshot.name
        self.labels = snapshot.labels
        self.annotations = snapshot.annotations
        self.sandboxId = snapshot.$sandbox.id
        self.projectId = snapshot.$project.id
        self.status = snapshot.status
        self.size = snapshot.size
        self.agentId = snapshot.agentId
        self.firecrackerVersion = snapshot.firecrackerVersion
        self.architecture = snapshot.architecture
        self.guestControlProtocolVersion = snapshot.guestControlProtocolVersion
        self.forkLayoutVersion = snapshot.forkLayoutVersion
        self.cpuTemplate = snapshot.cpuTemplate
        self.exportDesired = snapshot.exportDesired
        self.exportedAt = snapshot.exportedAt
        self.errorMessage = snapshot.errorMessage
        self.expiresAt = snapshot.expiresAt
        self.conditions = snapshot.conditions
        self.createdById = snapshot.$createdBy.id
        self.createdAt = snapshot.createdAt
    }
}
