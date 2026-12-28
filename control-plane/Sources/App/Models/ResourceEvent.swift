import Fluent
import StratoShared
import Vapor

/// The kind of principal a mutation is attributed to.
///
/// Mirrors `IAMPrincipalType` minus `group` (a group never acts) and plus
/// `system` (the control plane acting on its own — today only the sandbox
/// expiry sweep). Deliberately its own enum rather than a reuse: an audit
/// trail has to keep decoding rows written long before the current schema,
/// while `IAMPrincipalType` is free to follow the Cedar schema.
enum MutationActorType: String, Codable, CaseIterable, Sendable {
    case user
    case serviceAccount = "service_account"
    case workload
    case system
}

/// Who performed a mutation.
///
/// The attribution `resource_operations.user_id` used to carry, minus that
/// column's two limitations: it was a non-null *user* id, so it could name
/// neither a machine principal nor the control plane acting on its own, and
/// the latter had to be spelled as a sentinel UUID matching no real user. This
/// names the principal's type alongside its id, and carries no id at all for
/// `.system`.
struct MutationActor: Sendable, Equatable {
    let type: MutationActorType

    /// The principal's row id: a user, a service account, or a workload
    /// registration. Nil for `.system`, which is not a row.
    let id: UUID?

    static func user(_ id: UUID) -> MutationActor { MutationActor(type: .user, id: id) }
    static func serviceAccount(_ id: UUID) -> MutationActor { MutationActor(type: .serviceAccount, id: id) }
    static func workload(_ id: UUID) -> MutationActor { MutationActor(type: .workload, id: id) }

    /// The control plane acting with no principal behind it — the sandbox
    /// expiry sweep (issue #424).
    static let system = MutationActor(type: .system, id: nil)

    /// The service account or workload that acted. Nil for a person and for the
    /// control plane itself.
    var machine: IAMPrincipal? {
        switch (type, id) {
        case (.serviceAccount, let id?): .serviceAccount(id)
        case (.workload, let id?): .workload(id)
        default: nil
        }
    }
}

/// Which half of a mutation's life a `ResourceEvent` row records.
///
/// The table is append-only, so a mutation that finishes does not update its
/// request — it appends a second row. Deletes do this because their success
/// disappears with the resource: a client cannot tell a resource *not being
/// there* from never-existed or not-authorized (STR-147). Failures do it too,
/// because the resource forgets them: once it settles at the generation that
/// abandoned the failed intent, its `conditions` read as a success (STR-460).
/// Every other success is readable off the `conditions`.
/// Guest configuration records both outcomes: terminal guest failures must
/// survive later enclosing VM goals. A failure at the same realized generation
/// may append after completion; a later generation cannot rewrite it.
enum ResourceEventPhase: String, Codable, CaseIterable, Sendable {
    /// A mutation was accepted. Every row written at mutation time.
    case requested
    /// The mutation reached its goal. Appended by the finalizer reap for a
    /// delete, or after validated guest configuration and host convergence.
    case completed
    /// The mutation failed: the agent refused it, it never reached an agent, or
    /// its deadline passed. `failureReason` says why, in the words the
    /// resource's `degraded` condition and the `operation.failed` webhook use.
    /// Guest configuration failures carry no reason: the facade projects a safe
    /// one, and arbitrary guest errors are never stored in this ledger.
    case failed
}

/// One append-only record of a resource mutation: who asked for it, what it
/// acted on, which mutation it was, and the generation the owning agent has to
/// reach for it to be converged (ADR 0001, stage 2).
///
/// Rows are appended inside the mutation's own transaction and are never
/// updated and never swept — an audit trail that admits no edits is the point.
/// There is deliberately no retention policy; revisit only if volume demands
/// one.
///
/// Every id column is foreign-key-free for the reason `resource_operations`
/// has none, only more so: the record has to outlive both the resource it
/// describes (after a successful delete it is the last evidence the resource
/// existed) and the principal that mutated it.
///
/// This is the durable home of mutation attribution, and since ADR 0001 stage
/// 11 (STR-152) the only one — `resource_operations.user_id` was the other, and
/// went with its table. Unlike `user_id` this row can name a machine principal,
/// which is what unblocks JWT-SVID mutations (STR-15).
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class ResourceEvent: Model, @unchecked Sendable {
    static let schema = "resource_events"

    @ID(key: .id)
    var id: UUID?

    @Enum(key: "actor_type")
    var actorType: MutationActorType

    @OptionalField(key: "actor_id")
    var actorID: UUID?

    /// Who performed the mutation.
    var actor: MutationActor { MutationActor(type: actorType, id: actorID) }

    @Enum(key: "resource_kind")
    var resourceKind: OperationResourceKind

    @Field(key: "resource_id")
    var resourceID: UUID

    /// The resource's name when it was mutated, so a delete stays readable
    /// after the row it names is gone.
    @OptionalField(key: "resource_name")
    var resourceName: String?

    @Enum(key: "mutation")
    var mutation: VMOperationKind

    /// Whether this row records the request or its outcome (STR-147). Rows
    /// written before the column existed are `requested`, which is what every
    /// one of them was.
    @Enum(key: "phase")
    var phase: ResourceEventPhase

    /// The resource's generation once the mutation applied — the generation an
    /// agent's observed report has to reach before this mutation counts as
    /// converged. Nil when the resource could not be read back (it has no
    /// generation to name), and, for the mutations that do not bump one
    /// (a VM reboot is an action, not a state), simply the generation the
    /// mutation was issued against.
    @OptionalField(key: "target_generation")
    var targetGeneration: Int64?

    /// Why the mutation failed. Only on `failed` rows.
    @OptionalField(key: "failure_reason")
    var failureReason: String?

    @OptionalField(key: "organization_id")
    var organizationID: UUID?

    @OptionalField(key: "project_id")
    var projectID: UUID?

    /// The trace of the request, for the agent's work and the outcome to join
    /// (STR-463). Only on `requested` rows, and nil for an untraced request.
    @OptionalField(key: "traceparent")
    var traceparent: String?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}
}

extension ResourceEvent {
    /// Everything about a resource that its mutation event snapshots: where it
    /// sits in the organization hierarchy, what it is called, and where its
    /// desired state has got to.
    ///
    /// Every field is optional because resolution is best-effort. A project
    /// with no organization, or a resource already removed, still deserves an
    /// attribution record — an all-or-nothing context would drop exactly the
    /// events that are hardest to reconstruct later.
    struct Scope: Sendable, Equatable {
        var organizationID: UUID? = nil
        var projectID: UUID? = nil
        var resourceName: String? = nil
        var generation: Int64? = nil
    }

    /// Reads a resource's current scope. Callers recording a mutation must
    /// resolve this *after* applying it: the generation it captures is the one
    /// the mutation just set.
    static func scope(
        of kind: OperationResourceKind, id: UUID, on db: any Database
    ) async throws -> Scope {
        var scope = Scope()
        switch kind {
        case .virtualMachine:
            guard let vm = try await VM.find(id, on: db) else { return scope }
            scope.projectID = vm.$project.id
            scope.resourceName = vm.name
            scope.generation = vm.generation
        case .sandbox:
            guard let sandbox = try await Sandbox.find(id, on: db) else { return scope }
            scope.projectID = sandbox.$project.id
            scope.resourceName = sandbox.name
            scope.generation = sandbox.generation
        case .volume:
            guard let volume = try await Volume.find(id, on: db) else { return scope }
            scope.projectID = volume.$project.id
            scope.resourceName = volume.name
            scope.generation = volume.generation
        case .volumeSnapshot:
            guard let snapshot = try await VolumeSnapshot.find(id, on: db) else { return scope }
            scope.projectID = snapshot.$project.id
            scope.resourceName = snapshot.name
            scope.generation = snapshot.generation
        case .vmCheckpoint:
            guard let snapshot = try await VMSnapshot.find(id, on: db) else { return scope }
            scope.projectID = snapshot.$project.id
            scope.resourceName = snapshot.name
            scope.generation = snapshot.generation
        case .sandboxSnapshot:
            guard let snapshot = try await SandboxSnapshot.find(id, on: db) else { return scope }
            scope.projectID = snapshot.$project.id
            scope.resourceName = snapshot.name
            scope.generation = snapshot.generation
        }
        guard let projectID = scope.projectID,
            let project = try await Project.find(projectID, on: db)
        else { return scope }
        scope.organizationID = try await project.getRootOrganizationId(on: db)
        return scope
    }

    /// The resource's current generation. Nil when its row is gone — there is
    /// no generation to name.
    ///
    /// Separate from `scope` so a caller that resolved the scope *before*
    /// applying a mutation can refresh just this: the generation is the only
    /// part of the scope a mutation moves, and the rest has to be read while
    /// the row is certain to still exist.
    ///
    /// Projected to the one column rather than a `find`: this runs in every
    /// lifecycle mutation's transaction, and `vms` is a wide row to fetch for
    /// a single `Int64`. Only `generation` may be read off the returned model
    /// — no other property was selected.
    static func generation(
        of kind: OperationResourceKind, id: UUID, on db: any Database
    ) async throws -> Int64? {
        switch kind {
        case .virtualMachine:
            return try await VM.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        case .sandbox:
            return try await Sandbox.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        case .volume:
            return try await Volume.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        case .volumeSnapshot:
            return try await VolumeSnapshot.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        case .vmCheckpoint:
            return try await VMSnapshot.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        case .sandboxSnapshot:
            return try await SandboxSnapshot.query(on: db)
                .filter(\.$id == id)
                .field(\.$generation)
                .first()?.generation
        }
    }

    /// Appends the event for one mutation.
    ///
    /// Call this inside the mutation's own transaction, after the mutation has
    /// applied. It throws rather than logging on failure, so a mutation that
    /// cannot be attributed rolls back instead of applying unrecorded — the
    /// whole value of the table is that it is not missing rows.
    ///
    /// `scope` is a parameter because `ResourceMutation.accept` already
    /// resolves one for the operation's webhook delivery context; anyone else
    /// leaves it nil and this resolves its own.
    ///
    /// `phase` defaults to `.requested`, which is what a mutation records. The
    /// terminal counterpart is appended by whoever observes the outcome — for
    /// a delete, `FinalizableResource.reap`.
    @discardableResult
    static func record(
        _ mutation: VMOperationKind,
        resourceKind: OperationResourceKind,
        resourceID: UUID,
        actor: MutationActor,
        phase: ResourceEventPhase = .requested,
        failureReason: String? = nil,
        scope: Scope? = nil,
        on db: any Database
    ) async throws -> ResourceEvent {
        let resolved: Scope
        if let scope {
            resolved = scope
        } else {
            resolved = try await Self.scope(of: resourceKind, id: resourceID, on: db)
        }

        let event = ResourceEvent()
        event.actorType = actor.type
        event.actorID = actor.id
        event.resourceKind = resourceKind
        event.resourceID = resourceID
        event.resourceName = resolved.resourceName
        event.mutation = mutation
        event.phase = phase
        event.targetGeneration = resolved.generation
        event.failureReason = failureReason
        event.organizationID = resolved.organizationID
        event.projectID = resolved.projectID
        event.traceparent = phase == .requested ? TraceContext.current : nil
        try await event.save(on: db)
        return event
    }

    /// Appends a `failed` event for every request that a failure at
    /// `failedGeneration` settles, so its verdict outlives the resource's
    /// `degraded` condition (STR-460).
    ///
    /// These are the requests `OperationFacade.verdict` reads that condition
    /// as failing: the one that asked for `failedGeneration`, and any older one
    /// the agent never confirmed. A request that already has its failure keeps
    /// it.
    ///
    /// Call this in the transaction that records the failure, under the
    /// resource's row lock. Deletes are left out because only the resource's
    /// absence settles them, and guest configuration because
    /// `VMGuestConfigMutation.recordOperationFailure` settles it.
    static func recordFailures<R: ConvergingResource>(
        of resource: R, at failedGeneration: Int64, reason: String, on db: any Database
    ) async throws {
        let resourceID = try resource.requireID()
        let observedGeneration = resource.observedGeneration
        let events = try await ResourceEvent.query(on: db)
            .filter(\.$resourceKind == R.operationResourceKind)
            .filter(\.$resourceID == resourceID)
            .filter(\.$mutation !~ [.delete, .guestConfig])
            .filter(\.$phase ~~ [.requested, .failed])
            .filter(\.$targetGeneration <= failedGeneration)
            .group(.or) { group in
                group.filter(\.$targetGeneration == failedGeneration)
                    .filter(\.$targetGeneration > observedGeneration)
            }
            .all()
        let settled = Set(events.filter { $0.phase == .failed }.compactMap(\.targetGeneration))
        for request in events where request.phase == .requested {
            guard let target = request.targetGeneration, !settled.contains(target) else { continue }
            try await record(
                request.mutation, resourceKind: R.operationResourceKind, resourceID: resourceID,
                actor: .system, phase: .failed, failureReason: reason,
                scope: .init(
                    organizationID: request.organizationID, projectID: request.projectID,
                    resourceName: request.resourceName, generation: target),
                on: db)
        }
    }

    /// The newest event of `phase` for a resource, or nil if it has none.
    ///
    /// Two readers: the operations façade, asking "did this delete finish?"
    /// (`.completed`) after the row it names is gone, and the observed-state
    /// applier, asking "which mutation just converged?" (`.requested`) to name
    /// it in the completion webhook.
    static func latest(
        _ phase: ResourceEventPhase,
        resourceKind: OperationResourceKind,
        resourceID: UUID,
        on db: any Database
    ) async throws -> ResourceEvent? {
        try await ResourceEvent.query(on: db)
            .filter(\.$resourceKind == resourceKind)
            .filter(\.$resourceID == resourceID)
            .filter(\.$phase == phase)
            .sort(\.$createdAt, .descending)
            .first()
    }
}
