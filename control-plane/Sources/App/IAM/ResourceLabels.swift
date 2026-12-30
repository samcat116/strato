import Fluent
import SQLKit
import Vapor

/// A resource that carries labels and annotations (STR-465).
///
/// - **Labels** are for access decisions, so changing one takes
///   `IAMRoleRegistry.labelAction` on top of the resource's own update action.
/// - **Annotations** are free-form notes. Nothing may use one to decide access,
///   which is why the resource's update action is enough to change them.
///
/// Neither is inherited: a project's labels say nothing about the VMs in it.
///
/// A copy of a resource's data starts with the labels of what it came from
/// (`Request.authorizedCopyLabels`). Without that, copying the data would be a
/// way around the access decided for it.
///
/// Policies read a resource's own labels as Cedar tags, and never its
/// annotations. So that nobody relabels a resource to get around a policy, a key
/// can be locked at an organization or folder (`LabelKeyLock`).
///
/// They are control-plane data only: apart from a VM's annotations, no agent is
/// told, so changing one must not advance a generation.
///
/// To add a type: two columns in a migration, this conformance, `Validate` on
/// its create and update bodies, `Request.authorizedLabelChange` before the
/// update is saved, and `Request.metadataFilters` on its lists.
protocol LabeledResource: AnyObject {
    var labels: [String: String] { get set }
    var annotations: [String: String] { get set }
}

extension Organization: LabeledResource {}
extension OrganizationalUnit: LabeledResource {}
extension Project: LabeledResource {}
extension VM: LabeledResource {}
extension Sandbox: LabeledResource {}
extension Image: LabeledResource {}
extension Volume: LabeledResource {}
extension VolumeSnapshot: LabeledResource {}
extension SandboxSnapshot: LabeledResource {}
extension VMSnapshot: LabeledResource {}
extension LogicalNetwork: LabeledResource {}
extension FloatingIP: LabeledResource {}
extension LoadBalancer: LabeledResource {}
extension ObjectStorageBucket: LabeledResource {}
extension SecurityGroup: LabeledResource {}
extension DNSZone: LabeledResource {}
extension DNSRecord: LabeledResource {}
extension ServiceAccount: LabeledResource {}
extension Site: LabeledResource {}
extension Agent: LabeledResource {}
extension Group: LabeledResource {}

/// The labels that a request may store, decided before it took any lock.
protocol AuthorizedLabels: Sendable {
    /// Puts the labels on `resource`, which the caller saves in the same
    /// transaction. Prefer `save(labelsBy:authorized:on:)` where the save is at
    /// hand. Refused with `409` when the decision doesn't hold anymore.
    func apply<Resource: Model & LabeledResource>(
        to resource: Resource, on db: any Database
    ) async throws where Resource.IDValue == UUID
}

/// The labels that a new resource may start with in `container`.
struct AuthorizedInitialLabels: AuthorizedLabels {
    let values: [String: String]
    let container: IAMNode
    /// The locks of these keys in `container` that were checked: the caller may
    /// pass them, or copies a label that is there already.
    let locks: Set<UUID>

    func apply<Resource: Model & LabeledResource>(
        to resource: Resource, on db: any Database
    ) async throws where Resource.IDValue == UUID {
        resource.labels = values
        guard !values.isEmpty else { return }
        let chain = try await LabelKeyLocks.holdPlace(in: container, on: db)
        try await LabelKeyLocks.requireOnly(locks, along: chain, keys: Set(values.keys), on: db)
    }
}

/// A change of labels that the caller may make, decided on the labels a resource
/// had before the request took any lock.
struct AuthorizedLabelChange: AuthorizedLabels {
    let node: IAMNode
    let old: [String: String]
    let new: [String: String]
    /// The locks of the changed keys that the caller may pass.
    let locks: Set<UUID>

    /// Refused with `409` when somebody else changed the labels since they were
    /// read. The new ones replace all of them, so storing them would undo that
    /// change, and nobody decided whether this caller may: the label could be
    /// locked, or the resource now be in reach of a policy it wasn't before. The
    /// same goes when the resource was moved to where a changed key is locked.
    ///
    /// Call it before the transaction takes a quota lock. It waits for moves,
    /// which take those too.
    func apply<Resource: Model & LabeledResource>(
        to resource: Resource, on db: any Database
    ) async throws where Resource.IDValue == UUID {
        guard db.inTransaction else {
            throw Abort(.internalServerError, reason: "Changing labels takes a transaction")
        }
        let sql = try db.requireSQL()
        let row = try await sql.raw(
            "SELECT labels FROM \(ident: Resource.schema) WHERE id = \(bind: resource.requireID()) FOR NO KEY UPDATE"
        ).first()
        guard let row else { throw Abort(.notFound, reason: "This resource no longer exists") }
        let current = try row.decode(column: "labels", as: [String: String].self)
        guard current == old || current == new else {
            throw Abort(
                .conflict,
                reason: "Somebody else just changed these labels. Nothing was saved. Load them again and retry.")
        }
        let chain = try await LabelKeyLocks.holdPlace(of: node, on: db)
        try await LabelKeyLocks.requireOnly(
            locks, along: chain, keys: LabelKeyLocks.changed(from: old, to: new), on: db)
        resource.labels = new
    }
}

/// The labels and annotations of a snapshot are the only part of it that a
/// caller can change.
struct UpdateSnapshotRequest: Content, ValidatedRequestBody {
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
    }
}

extension Request {
    /// What an update changes of a resource's labels, or nil when it changes none.
    ///
    /// Throws `403` when the update changes labels and the caller may not, so
    /// call it before anything is saved: the whole request is refused, never
    /// stored without its labels. Sending back the labels a resource already
    /// has is not a change, so an editor can save a form that contains them.
    ///
    /// Hand the result to `save(labelsBy:authorized:on:)`, which refuses when the
    /// labels aren't the ones this decided on anymore.
    func authorizedLabelChange(
        _ requested: [String: String]?, of resource: some LabeledResource, at node: IAMNode
    ) async throws -> AuthorizedLabelChange? {
        guard let requested, requested != resource.labels else { return nil }
        let old = resource.labels
        let locks = try await requireLabelChange(from: old, to: requested, on: node)
        return AuthorizedLabelChange(node: node, old: old, new: requested, locks: locks)
    }

    /// `authorizedLabelChange` for an update that saves `resource` as it was
    /// read: also puts the new annotations on it, once the labels are allowed.
    func authorizedMetadataChange(
        _ labels: [String: String]?, annotations: [String: String]?, to resource: some LabeledResource,
        at node: IAMNode
    ) async throws -> AuthorizedLabelChange? {
        let change = try await authorizedLabelChange(labels, of: resource, at: node)
        if let annotations { resource.annotations = annotations }
        return change
    }

    /// The labels a new resource starts with. Setting any takes the label
    /// action on `container`, because the resource doesn't exist yet. Those that
    /// the caller carries (`OwnLabels`) don't take it, also where their key is
    /// locked: an admin gave them that value. A block of the label action still
    /// counts.
    ///
    /// - Parameter acceptingOwn: false for a group, whose labels are carried by
    ///   its members. Whoever makes groups would pass on their own access.
    ///
    /// Asks for `action` on `container` once more, now with the labels, because
    /// a policy may say which labels a new resource can have. The caller has
    /// asked without them before, so that nobody without the action gets here.
    func authorizedInitialLabels(
        _ requested: [String: String]?, in container: IAMNode, creatingWith action: String, acceptingOwn: Bool = true
    ) async throws -> AuthorizedInitialLabels {
        let labels = requested ?? [:]
        var locks: Set<UUID> = []
        if !labels.isEmpty {
            let own = acceptingOwn ? try await ownLabels(among: labels, in: container) : []
            locks = try await requireNewLabels(labels, own: own, in: container)
        }
        try await requireCreation(action, on: container, labels: labels)
        return AuthorizedInitialLabels(values: labels, container: container, locks: locks)
    }

    /// The labels a copy of `source` starts with: the source's own, which takes
    /// no permission, or the ones requested. Adding, changing or removing one
    /// takes the label action on `container`, because the copy doesn't exist yet.
    ///
    /// So does taking one along from another project, `sourceProjectID`, to where
    /// its key is locked: who set it there needed no permission at the lock.
    ///
    /// Asks for `action` again like `authorizedInitialLabels` does, on `node`
    /// where that isn't the container but the source.
    func authorizedCopyLabels(
        _ requested: [String: String]?, of source: some LabeledResource, from sourceProjectID: UUID,
        in container: IAMNode, creatingWith action: String, on node: IAMNode? = nil
    ) async throws -> AuthorizedInitialLabels {
        let labels = requested ?? source.labels
        let kept = Set(labels.keys).filter { labels[$0] == source.labels[$0] }
        var locks = try await requireLabelLocksAllowCopy(
            of: kept, from: IAMNode(type: .project, id: sourceProjectID), to: container)
        if labels != source.labels {
            locks.formUnion(try await requireLabelChange(from: source.labels, to: labels, on: container))
        }
        try await requireCreation(action, on: node ?? container, labels: labels)
        return AuthorizedInitialLabels(values: labels, container: container, locks: locks)
    }

    /// Stores what the body changes of a snapshot's labels and annotations. The
    /// agent isn't told: they are control-plane data only. The caller has
    /// checked that the snapshot is the one the path names, and `action` on it.
    func updateLabels<Snapshot: SnapshotArtifactResource & LabeledResource>(of snapshot: Snapshot) async throws {
        let update = try content.decodeValidated(UpdateSnapshotRequest.self)
        let labels = try await authorizedLabelChange(
            update.labels, of: snapshot, at: IAMNode(type: Snapshot.iamNodeType, id: snapshot.requireID()))
        try await db.transaction { db in
            guard try await snapshot.lockAndRefresh(on: db) else {
                throw Abort(.notFound, reason: "Snapshot no longer exists")
            }
            try snapshot.requireNotTerminating()
            if let annotations = update.annotations { snapshot.annotations = annotations }
            try await snapshot.save(labelsBy: self.requireMutationActor(), authorized: labels, on: db)
        }
    }

    /// The label action on `node`, and wherever a key that changes is locked.
    /// Returns those locks. Pass on these and never locks that are read again
    /// later: one that was added in between is one that nobody checked.
    private func requireLabelChange(
        from old: [String: String], to new: [String: String], on node: IAMNode
    ) async throws -> Set<UUID> {
        try await authorize(
            IAMRoleRegistry.labelAction, on: node, newLabels: new,
            "Changing labels requires '\(IAMRoleRegistry.labelAction)'. Nothing was saved.", hint: "Nothing was saved.")
        return try await requireLabelLocksAllow(
            LabelKeyLocks.changed(from: old, to: new), at: node, "Changing it")
    }

    /// Returns the locks that `labels` may pass: those that were checked, and
    /// those of the caller's own labels, which no lock stops.
    private func requireNewLabels(
        _ labels: [String: String], own: Set<String>, in container: IAMNode
    ) async throws -> Set<UUID> {
        let decision = try await decision(IAMRoleRegistry.labelAction, on: container, newLabels: labels)
        let others = labels.filter { !own.contains($0.key) }
        guard decision.allowed || (others.isEmpty && !decision.isBlocked) else {
            let list = others.map { "'\($0.key): \($0.value)'" }.sorted().joined(separator: ", ")
            let hint =
                others.isEmpty
                ? "Nothing was saved."
                : "Without it, you can only set labels that you carry through a group, not \(list). Nothing was saved."
            throw try await refusal(
                of: IAMRoleRegistry.labelAction, on: container,
                "Setting labels requires '\(IAMRoleRegistry.labelAction)'. \(hint)", hint: hint, decision: decision)
        }
        let checked = try await requireLabelLocksAllow(Set(others.keys), at: container, "Setting it")
        guard !own.isEmpty else { return checked }
        let chain = try await IAMResourceTree.resolve(container, cache: iamCache, on: db).chain
        return checked.union(try await LabelKeyLocks.along(chain, keys: own, on: db).map { try $0.requireID() })
    }

    private func requireCreation(_ action: String, on node: IAMNode, labels: [String: String]) async throws {
        try await authorize(
            action, on: node, newLabels: labels, "A policy here doesn't allow '\(action)' with these labels.",
            hint: "It depends on the labels of what you create.")
    }
}
