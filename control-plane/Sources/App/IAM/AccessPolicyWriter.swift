import Fluent
import Foundation
import SQLKit
import Vapor

/// Checks a policy against its author's rights and saves it (#2002).
///
/// Permission is asked before the transaction and the policy's revision is
/// checked inside it, so what was asked about is what gets changed.
struct AccessPolicyWriter {
    let req: Request
    /// The set of files that is being applied, which may change its own policies
    /// and marks what it saves (#2040). Nil for the form and the API.
    var set: String?

    /// What an edit starts from.
    struct Current: Sendable {
        let policy: AccessPolicy
        let names: AccessPolicyStore.Names
        let id: UUID
        let revision: Int
    }

    /// A draft that passed every check.
    struct Checked: Sendable {
        let draft: AccessPolicyDraft
        /// Nil for a policy that makes people system admins.
        let organizationID: UUID?
        /// Pairs of someone from outside the organization and a place, which this
        /// change adds.
        let external: [(principal: IAMPrincipal, place: IAMNode)]
        /// Members of the organization whom this change names for the first time.
        /// Someone who leaves meanwhile would need another permission.
        let newMembers: [UUID]
        /// The label keys to lock along with it, by place.
        let labelLocks: [IAMNode: Set<String>]

        /// The keys that saving it locks somewhere.
        var lockedLabelKeys: [String] { labelLocks.values.reduce(into: Set()) { $0.formUnion($1) }.sorted() }
    }

    // MARK: - Checks

    /// - Parameter current: the policy that the draft replaces, if it exists.
    func check(_ draft: AccessPolicyDraft, replacing current: Current? = nil) async throws -> Checked {
        if current == nil, let endsAt = draft.endsAt, endsAt <= Date() {
            throw Abort(.badRequest, reason: "The date in 'until' has passed")
        }
        let before = current.map { AccessPolicyDraft($0.policy, names: $0.names) }
        let draft = try draft.validated(
            nameChanged: draft.name != before?.name, permissionsChanged: draft.permissions != before?.permissions)
        let added = draft.names.places.subtracting(before?.names.places ?? [])

        // 1. The author may set policy at every place, old and new.
        if let current {
            try await requireControl(of: current)
            try await Self.requireWhole(current, on: req.db)
        }
        guard before == nil || before?.isForInstallation == draft.isForInstallation else {
            throw Abort(
                .badRequest,
                reason: "Making someone system admin takes a policy of its own. Add a new one")
        }
        if draft.isForInstallation { return try await checkForInstallation(draft, replacing: before) }
        let allowed = try await req.canFilter("iam:setPolicy", on: Array(added))
        if let missing = added.subtracting(allowed).first {
            throw try await req.refusal(
                of: "iam:setPolicy", on: missing,
                "You can't set policies at \(describe(added.subtracting(allowed)))")
        }

        // One organization, which owns the policy.
        let resolutions = try await IAMResourceTree.resolve(
            Array(draft.names.places), cache: req.iamCache, on: req.db)
        let roots = Set(resolutions.values.map { $0.chain.last })
        guard let root = roots.first, let root, root.type == .organization else {
            throw Abort(.badRequest, reason: "A policy can only apply to an organization and what is in it")
        }
        guard roots.count == 1, current == nil || current?.policy.organizationID == root.id else {
            throw Abort(.badRequest, reason: "Every place of a policy must be in the same organization")
        }
        if draft.customRoleID == nil {
            try requireReach(of: draft)
        } else if !added.isEmpty || draft.condition != nil || !draft.names.labelKeys.isEmpty {
            // A condition compiles from the listed permissions, and there are none.
            // Labels narrow the listed permissions too.
            let addition = !added.isEmpty ? "places" : draft.condition != nil ? "a condition" : "labels"
            throw Abort(
                .conflict,
                reason:
                    "This policy takes its permissions from a role. List its permissions before adding \(addition)")
        }

        let (external, newMembers) = try await requireNames(of: draft, replacing: before, organizationID: root.id)
        try await requireAdministratorOnlyActions(of: draft, replacing: before, added: added)
        if draft.effect == .block { try await requireWayBack(from: draft, chains: resolutions.mapValues(\.chain)) }
        try await requireCondition(of: draft)
        let labelLocks = try await labelLocks(for: draft, replacing: before, chains: resolutions.mapValues(\.chain))
        return Checked(
            draft: draft, organizationID: root.id, external: external, newMembers: newMembers, labelLocks: labelLocks)
    }

    /// A policy that makes people system admins (#2008).
    private func checkForInstallation(
        _ draft: AccessPolicyDraft, replacing before: AccessPolicyDraft?
    ) async throws -> Checked {
        guard set == nil else {
            throw Abort(
                .badRequest,
                reason: "Files hold the policies of one organization, so '\(SystemAdmins.permission)' can't be in them")
        }
        try await req.requirePlatformAction(
            "platform:manageSystemAdmins", "Only a system administrator can make someone system administrator")
        try await requireExisting(draft.names.who.subtracting(before?.names.who ?? []))
        // Refuses keys to lock: the installation isn't a place for a lock.
        let labelLocks = try await labelLocks(for: draft, replacing: before, chains: [:])
        return Checked(draft: draft, organizationID: nil, external: [], newMembers: [], labelLocks: labelLocks)
    }

    static let noAdministratorLeft = Abort(
        .conflict,
        reason:
            "The organization would have no administrator left. One person needs 'admin' on it by name, without an end date"
    )

    /// What `save` checks after its write, asked before it, for a preview.
    func requireAdministrator(after changes: [Change], in organizationID: UUID?) async throws {
        let replaced = changes.compactMap { $0.replaced?.id }
        guard let organizationID else {
            guard !replaced.isEmpty, try await SystemAdmins.hasLasting(on: req.db),
                try await !SystemAdmins.hasLasting(withoutPolicies: replaced, on: req.db)
            else { return }
            for draft in changes.compactMap({ $0.checked?.draft })
            where try await SystemAdmins.wouldLast(draft, on: req.db) { return }
            throw SystemAdmins.noneLeft
        }
        guard !replaced.isEmpty, try await OrganizationAdmins.hasLasting(organizationID, on: req.db),
            try await !OrganizationAdmins.hasLasting(organizationID, withoutPolicies: replaced, on: req.db)
        else { return }
        for draft in changes.compactMap({ $0.checked?.draft })
        where try await OrganizationAdmins.wouldLast(draft, of: organizationID, on: req.db) { return }
        throw Self.noAdministratorLeft
    }

    /// Whether the policy could have only these of its permissions, and nothing else
    /// about it changed. A place can be left with none that means anything there,
    /// or the organization without an administrator.
    func canReduce(_ current: Current, to permissions: [String]) async throws -> Bool {
        var draft = AccessPolicyDraft(current.policy, names: current.names)
        guard !draft.isForInstallation else { return false }
        draft.permissions = permissions
        do {
            try requireReach(of: draft)
            try await requireCondition(of: draft)
            let organizationID = current.policy.organizationID
            let checked = Checked(
                draft: draft, organizationID: organizationID, external: [], newMembers: [], labelLocks: [:])
            try await requireAdministrator(after: [.update(current, checked)], in: organizationID)
            return true
        } catch is any AbortError {
            return false
        }
    }

    /// The name must be free. The database decides that when a policy is saved;
    /// this is for a preview.
    func requireFreeName(_ checked: Checked, replacing current: Current?) async throws {
        let taken = AccessPolicy.query(on: req.db).filter(\.$organizationID == checked.organizationID)
            .filter(\.$name == checked.draft.name)
        if let current { taken.filter(\.$id != current.id) }
        if try await taken.first() != nil { throw Self.nameTaken(checked.draft.name) }
    }

    private static func nameTaken(_ name: String) -> Abort {
        Abort(.conflict, reason: "There is already a policy named '\(name)'")
    }

    /// Whoever changes or deletes a policy must hold every place it applies to:
    /// they would change access there too.
    func requireControl(of current: Current) async throws {
        switch current.policy.origin {
        case .signIn:
            guard try await SignInPolicies.kept(among: [current.policy], on: req.db).contains(current.id) else { break }
            throw Abort(
                .conflict,
                reason: "Sign-in made this policy and keeps it up to date. Change the provider's role mapping instead")
        case .files:
            if let set, current.policy.originRef == set { break }
            throw Abort(
                .conflict,
                reason:
                    "This policy comes from the files '\(current.policy.originRef ?? "")'. Change it there, or stop managing it from files"
            )
        case .manual, .invitation: break
        }
        let held = try await req.ruleAdministration(of: current.names.places, write: true)
        let missing = current.names.places.count - held.count
        guard missing == 0 else {
            throw Abort(
                .forbidden,
                reason:
                    "This policy also applies to \(missing) \(missing == 1 ? "place" : "places") where you can't set policies"
            )
        }
    }

    /// At least one permission must mean something at each place, and at a place
    /// narrowed by labels it must be about something that exists.
    private func requireReach(of draft: AccessPolicyDraft) throws {
        let entries = draft.entries
        let types = Set(
            IAMRoleRegistry.allActions.filter(entries.covers).flatMap(CedarSchemaBuilder.resourceTypes(for:)))
        for type in Set(draft.names.places.map(\.type)).sorted(by: { $0.rawValue < $1.rawValue })
        where types.isDisjoint(with: CedarSchemaBuilder.descendantTypes(of: type.cedarEntityType)) {
            throw Abort(.badRequest, reason: "None of these permissions means anything on a \(type.label)")
        }
        guard draft.effect == .allow, !draft.names.narrowing.places.isEmpty else { return }
        guard IAMRoleRegistry.allActions.contains(where: { entries.covers($0) && !$0.hasSuffix(":create") }) else {
            throw Abort(
                .badRequest,
                reason:
                    "What doesn't exist yet has no labels, so a place narrowed by labels can't allow creating. Allow it for the whole place in another policy"
            )
        }
    }

    /// Everyone named exists, and whoever is from outside the organization is
    /// there with permission.
    ///
    /// The permission is asked first, and an ID that nobody has counts as from
    /// outside, so a refusal doesn't tell whether it exists.
    private func requireNames(
        of draft: AccessPolicyDraft, replacing before: AccessPolicyDraft?, organizationID: UUID
    ) async throws -> (external: [(principal: IAMPrincipal, place: IAMNode)], newMembers: [UUID]) {
        let known = (before?.names.who ?? []).union(before?.names.except ?? [])
        // A label only counts for the members of the organization's own groups.
        let named = draft.names.who.union(draft.names.except).filter { $0.type != .label }
        var outside: Set<IAMPrincipal> = []
        for principal in named
        where try await CrossOrgBindingGate.isExternal(
            principalType: principal.type, principalID: principal.id, organizationID: organizationID, on: req.db)
        {
            outside.insert(principal)
        }

        var pairs: [(principal: IAMPrincipal, place: IAMNode)] = []
        let widened = before.map { widens($0, to: draft) } ?? true
        for principal in outside {
            for place in draft.names.places
            where widened || !known.contains(principal) || before?.names.places.contains(place) != true {
                pairs.append((principal, place))
            }
        }
        let places = Set(pairs.map(\.place))
        let allowed = try await req.canFilter("iam:grantExternal", on: Array(places))
        if let missing = places.subtracting(allowed).first {
            throw try await req.refusal(
                of: "iam:grantExternal", on: missing,
                "This policy names someone from outside the organization, which takes the iam:grantExternal permission at every place",
                hint: "The policy names someone from outside the organization.")
        }

        let new = named.subtracting(known)
        try await requireExisting(new)
        // Agents and service accounts have registrations too. Those don't act as
        // workloads, so a policy for one would do nothing.
        let workloads = new.filter { $0.type == .workload }.map(\.id)
        if !workloads.isEmpty {
            let acting = try await WorkloadRegistration.query(on: req.db)
                .filter(\.$id ~~ workloads).filter(\.$kind == .workload).count()
            guard acting == workloads.count else {
                throw Abort(.badRequest, reason: "One of the workloads belongs to an agent or a service account")
            }
        }
        guard draft.effect == .allow else { return ([], []) }
        return (
            pairs.filter { !known.contains($0.principal) || before?.names.places.contains($0.place) != true },
            new.subtracting(outside).filter { $0.type == .user }.map(\.id)
        )
    }

    private func requireExisting(_ principals: Set<IAMPrincipal>) async throws {
        let names = try await IAMPrincipalNames.names(of: Array(principals), on: req.db)
        if let missing = principals.first(where: { names[$0] == nil }) {
            throw Abort(.badRequest, reason: "There is no \(missing.type.rawValue) with the ID \(missing.id)")
        }
    }

    /// Whether the new version lets those who are named already do more, or for
    /// longer.
    private func widens(_ old: AccessPolicyDraft, to new: AccessPolicyDraft) -> Bool {
        let actions = { (draft: AccessPolicyDraft) in IAMRoleRegistry.allActions.filter(draft.entries.covers) }
        return !actions(new).isSubset(of: actions(old)) || new.condition != old.condition
            || new.names.narrowing != old.names.narrowing
            || (new.endsAt ?? .distantFuture) > (old.endsAt ?? .distantFuture)
    }

    /// Some actions reach past the place they are allowed at, so only whoever runs
    /// the whole installation hands them out (#1947).
    private func requireAdministratorOnlyActions(
        of draft: AccessPolicyDraft, replacing before: AccessPolicyDraft?, added: Set<IAMNode>
    ) async throws {
        guard draft.effect == .allow,
            let action = IAMRoleRegistry.systemAdminOnlyActions.filter(draft.entries.covers).min()
        else { return }
        if let before, added.isEmpty, draft.names.who.isSubset(of: before.names.who), !widens(before, to: draft) {
            return
        }
        try await req.requirePlatformAction(
            "platform:manageRules", "Only a system administrator can allow '\(action)'")
    }

    /// A block must not take away its author's right to change it.
    ///
    /// The author keeps that right at a container above the place, as long as the
    /// block doesn't reach there. A condition doesn't count as a way out: whether
    /// it holds can change.
    private func requireWayBack(from draft: AccessPolicyDraft, chains: [IAMNode: [IAMNode]]) async throws {
        guard draft.entries.covers(GuardrailStore.policyWriteAction) else { return }
        let author = try req.requireActingPrincipal()
        let identities = try await GroupMembers.identities(of: author, on: req.db)
        guard draft.everyone || !identities.isDisjoint(with: draft.names.who),
            identities.isDisjoint(with: draft.names.except)
        else { return }

        for place in draft.names.places {
            // From the top down to the first place that the block covers.
            let above = (chains[place] ?? []).reversed().prefix { !draft.names.places.contains($0) }
            if try await !req.canFilter(GuardrailStore.policyWriteAction, on: Array(above)).isEmpty { continue }
            guard try await req.can("platform:manageRules", on: .platform) else {
                throw Abort(
                    .conflict,
                    reason:
                        "This block would also stop you from changing it. Add yourself to 'except', or leave out iam:setPolicy"
                )
            }
        }
    }

    private func requireCondition(of draft: AccessPolicyDraft) async throws {
        guard let condition = draft.condition else { return }
        let source = ConditionalPolicyDescriptor(
            id: UUID(), name: draft.name, effect: draft.effect, permissions: draft.entries,
            callers: ConditionalPolicyDescriptor.callers(
                naming: draft.names.who.map(\.type), everyone: draft.everyone),
            condition: condition
        ).source
        do {
            // Refuses text that closes the expression and starts another policy.
            _ = try CedarAuthoredPolicyInspector.describe(
                cedarText: source.text, policyID: source.id, forWrite: true)
        } catch let error as CedarAuthoredPolicyTextError {
            throw Abort(.badRequest, reason: "The condition in 'when' isn't valid Cedar. \(error.reason)")
        }
        let schemaText = CedarSchemaBuilder.schemaText(roles: try await RoleStore.allDescriptors(on: req.db))
        if let issue = req.application.cedarEngine.policyIssue(schemaText: schemaText, policy: source) {
            throw Abort(.badRequest, reason: "The condition in 'when' doesn't fit this policy: \(issue)")
        }
    }

    /// The label keys to lock with a policy, by place, after asking whether the
    /// author may.
    private func labelLocks(
        for draft: AccessPolicyDraft, replacing before: AccessPolicyDraft?, chains: [IAMNode: [IAMNode]]
    ) async throws -> [IAMNode: Set<String>] {
        let places = draft.names.places.filter { $0.type == .organization || $0.type == .organizationalUnit }
        guard draft.lockLabelKeys?.isEmpty != false || !places.isEmpty else {
            throw Abort(
                .badRequest,
                reason:
                    "A label key can be locked at an organization or a folder, and this policy applies to neither")
        }
        var locks: [IAMNode: Set<String>] = [:]
        for place in places {
            let read = before.flatMap { $0.names.places.contains(place) ? $0.labelKeysToLock(at: place) : nil } ?? []
            let keys = draft.lockLabelKeys.map { Set($0) } ?? draft.labelKeysToLock(at: place).subtracting(read)
            guard !keys.isEmpty else { continue }
            let locked = try await LabelKeyLocks.along(chains[place] ?? [], keys: keys, on: req.db).map(\.key)
            let open = keys.subtracting(locked)
            if !open.isEmpty { locks[place] = open }
        }
        guard try await req.canFilter(IAMRoleRegistry.labelAction, on: Array(locks.keys)).count == locks.count else {
            throw Abort(
                .forbidden,
                reason:
                    "This policy depends on labels, and locking them takes '\(IAMRoleRegistry.labelAction)' where it applies. Ask somebody who has it\(set == nil ? ", or send an empty 'lockLabelKeys' to leave them open to change by the admins below" : " to apply the files")."
            )
        }
        return locks
    }

    // MARK: - Writes

    /// One write of a policy that passed its checks.
    enum Change: Sendable {
        case create(UUID, Checked)
        case update(Current, Checked)
        case delete(Current)

        fileprivate var isCompiled: Bool {
            // An older server compiles every block. This one compiles only conditions.
            switch self {
            case .create(_, let checked): checked.draft.isCompiled
            case .update(let current, let checked):
                checked.draft.isCompiled || AccessPolicyDraft(current.policy, names: current.names).isCompiled
            case .delete(let current): AccessPolicyDraft(current.policy, names: current.names).isCompiled
            }
        }

        fileprivate var checked: Checked? {
            switch self {
            case .create(_, let checked), .update(_, let checked): checked
            case .delete: nil
            }
        }

        fileprivate var replaced: Current? {
            switch self {
            case .update(let current, _), .delete(let current): current
            case .create: nil
            }
        }
    }

    /// - Returns: the new policy's ID, and the label keys that were locked with it.
    func create(_ draft: AccessPolicyDraft) async throws -> (id: UUID, lockedLabelKeys: [String]) {
        let checked = try await check(draft)
        let id = UUID()
        try await save(
            [.create(id, checked)], in: checked.organizationID, reason: "policy saved: \(checked.draft.name)")
        return (id, checked.lockedLabelKeys)
    }

    /// - Returns: the label keys that were locked with the change.
    func update(_ current: Current, to draft: AccessPolicyDraft) async throws -> [String] {
        let checked = try await check(draft, replacing: current)
        try await save(
            [.update(current, checked)], in: checked.organizationID, reason: "policy saved: \(checked.draft.name)")
        return checked.lockedLabelKeys
    }

    func delete(_ current: Current) async throws {
        try await requireControl(of: current)
        try await save(
            [.delete(current)], in: current.policy.organizationID, reason: "policy deleted: \(current.policy.name)")
    }

    /// Makes a policy from files one that people change directly.
    func detach(_ current: Current) async throws {
        guard current.policy.origin == .files, let set = current.policy.originRef else {
            throw Abort(.conflict, reason: "This policy doesn't come from files")
        }
        try await AccessPolicyWriter(req: req, set: set).requireControl(of: current)
        try await req.db.transaction { db in
            let policy = try await Self.locked(current, on: db)
            policy.origin = .manual
            policy.originRef = nil
            policy.revision += 1
            try await policy.save(on: db)
        }
    }

    /// Makes all of these changes, or none. Each has passed its checks.
    ///
    /// Runs with the organization and its projects held still, so that the last
    /// administrator can't be removed twice at once and no folder or project
    /// moves away in between.
    ///
    /// - Parameters:
    ///   - organizationID: whose policies these are, or nil for the ones that make
    ///     people system admins.
    ///   - precondition: what else must still be true once they are held.
    func save(
        _ changes: [Change], in organizationID: UUID?, reason: String,
        precondition: @Sendable @escaping (any Database) async throws -> Void = { _ in }
    ) async throws {
        let isCompiled = changes.contains(where: \.isCompiled)
        let author = req.actingUserID
        let (engine, set) = (req.application.cedarEngine, set)
        // A new policy may take the name of one that goes.
        let deletions = changes.filter { if case .delete = $0 { true } else { false } }
        let writes = changes.filter { if case .delete = $0 { false } else { true } }
        let names = writes.map { ($0.replaced?.names ?? .init(), $0.checked?.draft.names ?? .init()) }
        let newPrincipals = names.reduce(into: Set<IAMPrincipal>()) { new, change in
            let (before, after) = change
            new.formUnion(after.who.union(after.except).subtracting(before.who.union(before.except)))
        }
        let newMembers = Set(changes.flatMap { $0.checked?.newMembers ?? [] })
        let newPlaces = names.reduce(into: Set<IAMNode>()) { $0.formUnion($1.1.places.subtracting($1.0.places)) }
        let labelLocks = changes.reduce(into: [IAMNode: Set<String>]()) {
            $0.merge($1.checked?.labelLocks ?? [:]) { $0.union($1) }
        }
        // What is above each place, as the checks saw it.
        let places = changes.reduce(into: Set<IAMNode>()) { places, change in
            places.formUnion(change.replaced?.names.places ?? [])
            places.formUnion(change.checked?.draft.names.places ?? [])
        }
        let chains = try await IAMResourceTree.resolve(Array(places), cache: req.iamCache, on: req.db).values
            .map(\.chain).sorted { ($0.first?.id.uuidString ?? "") < ($1.first?.id.uuidString ?? "") }
        // Folders, and the sites and agents in them. What is in a project is held by
        // its project.
        let inFolders = chains.filter { chain in
            chain.contains { $0.type == .organizationalUnit } && !chain.contains { $0.type == .project }
        }
        try await PolicySetVersionService.withPolicySetChange(on: req.db) { db in
            guard let sql = db as? any SQLDatabase else {
                throw Abort(.internalServerError, reason: "Policy writes require a SQL database")
            }
            // First, as for a move, which then changes folders and projects.
            if let organizationID, !inFolders.isEmpty {
                try await FolderTreeService.lockFolderTree(organizationID: organizationID, on: db)
            }
            if organizationID == nil { try await SystemAdmins.lock(on: db) }
            try await AccessPolicyStore.keep(newPrincipals, on: db)
            if let organizationID {
                // Not FOR UPDATE: a role grant elsewhere holds a folder or project and
                // then refers to the organization, which would be a deadlock.
                try await sql.raw(
                    "SELECT id FROM organizations WHERE id = \(bind: organizationID) FOR NO KEY UPDATE"
                ).run()
            }
            for chain in chains { try await ProjectTransferIAM.lockForWrite(chain: chain, on: db) }
            try await AccessPolicyStore.keep(newPlaces, on: db)
            for chain in inFolders {
                guard let place = chain.first, try await IAMResourceTree.ancestors(of: place, on: db) == chain
                else { throw Self.movedFolder }
            }
            try await precondition(db)
            if let organizationID {
                try await Self.keepMembers(newMembers, of: organizationID, on: db)
            }
            // Before the policies' own rows, which a deletion of a place takes last.
            for (place, keys) in labelLocks.sorted(by: { $0.key.id.uuidString < $1.key.id.uuidString }) {
                _ = try await LabelKeyLocks.lock(keys, at: place, createdBy: author, on: db)
            }
            let hadAdmin = try await Self.hasAdministrator(organizationID, on: db)
            for change in deletions + writes {
                try await Self.write(change, set: set, author: author, engine: engine, on: db)
            }
            if hadAdmin, try await !Self.hasAdministrator(organizationID, on: db) {
                throw organizationID == nil ? SystemAdmins.noneLeft : Self.noAdministratorLeft
            }
            if isCompiled {
                try await PolicySetVersionService.bump(reason: reason, changedBy: author, on: db)
            }
        }
        if isCompiled { await req.application.announcePolicySetChange() }
        for change in changes {
            for pair in change.checked?.external ?? [] {
                await CrossOrgBindingGate.recordCrossOrgEvent(
                    .crossOrgGrant, principalType: pair.principal.type, principalID: pair.principal.id,
                    role: change.checked?.draft.permissions.joined(separator: ", ") ?? "", node: pair.place, req: req)
            }
            if let organizationID, let replaced = change.replaced {
                await recordRemovedOutsiders(
                    replaced, keeping: change.checked?.draft.names ?? .init(), organizationID: organizationID)
            }
        }
        if organizationID == nil { await recordSystemAdmins(changes) }
    }

    private static func hasAdministrator(_ organizationID: UUID?, on db: any Database) async throws -> Bool {
        guard let organizationID else { return try await SystemAdmins.hasLasting(on: db) }
        return try await OrganizationAdmins.hasLasting(organizationID, on: db)
    }

    /// Whom these changes made system admin, and whom they removed.
    private func recordSystemAdmins(_ changes: [Change]) async {
        let actor = await req.auditActorMetadata()
        for change in changes {
            let before = change.replaced?.names.who ?? []
            let after = change.checked?.draft.names.who ?? []
            let events =
                after.subtracting(before).map { ($0, "iam.platform_admin_granted", "grant") }
                + before.subtracting(after).map { ($0, "iam.platform_admin_revoked", "revoke") }
            for (person, event, action) in events {
                await req.audit.record(
                    AuditRecord(
                        eventType: event, userID: req.actingUserID, username: req.auditUsername,
                        apiKeyID: req.apiKey?.id, method: req.method.rawValue, path: req.url.path,
                        resourceType: "user", resourceID: person.id.uuidString, action: action,
                        sourceIP: req.auditClientIP, adminBypass: true,
                        metadata: ["via": "policy"].merging(actor) { $1 }))
            }
        }
    }

    private static func write(
        _ change: Change, set: String?, author: UUID?, engine: any CedarEngine, on db: any Database
    ) async throws {
        let policy: AccessPolicy
        let draft: AccessPolicyDraft
        switch change {
        case .delete(let current):
            _ = try await locked(current, on: db)
            try await AccessPolicy.query(on: db).filter(\.$id == current.id).delete()
            return
        case .create(let id, let checked):
            draft = checked.draft
            policy = AccessPolicy(
                id: id, organizationID: checked.organizationID, name: draft.name, description: draft.description,
                effect: draft.effect, permissions: draft.permissions, everyone: draft.everyone,
                condition: draft.condition, labels: StoredPolicyLabels(draft.names), endsAt: draft.endsAt,
                origin: set == nil ? .manual : .files,
                originRef: set, createdBy: author)
            try await namingConflicts(draft.name) { try await policy.create(on: db) }
            try await AccessPolicyStore.insertNames(
                of: policy, draft.names, on: db)
        case .update(let current, let checked):
            draft = checked.draft
            policy = try await locked(current, on: db)
            try await requireWhole(current, on: db)
            policy.name = draft.name
            policy.description = draft.description
            policy.permissions = draft.permissions
            policy.customRoleID = draft.customRoleID
            policy.everyone = draft.everyone
            policy.condition = draft.condition
            policy.labels = StoredPolicyLabels(draft.names)
            policy.endsAt = draft.endsAt
            policy.revision += 1
            if let set {
                policy.origin = .files
                policy.originRef = set
            } else if policy.origin == .signIn {
                // No provider keeps it, so now it is whoever's changed it.
                policy.origin = .manual
                policy.originRef = nil
            }
            try await namingConflicts(draft.name) { try await policy.save(on: db) }
            try await AccessPolicyStore.replaceNames(of: policy, with: draft.names, on: db)
        }
        if policy.effect == .block {
            try await PolicyBlockMirror.write(policy, names: draft.names, engine: engine, on: db)
        }
    }

    private func recordRemovedOutsiders(
        _ current: Current, keeping names: AccessPolicyStore.Names, organizationID: UUID
    ) async {
        guard current.policy.effect == .allow else { return }
        for principal in current.names.who {
            let gone =
                names.who.contains(principal)
                ? current.names.places.subtracting(names.places) : current.names.places
            guard !gone.isEmpty,
                (try? await CrossOrgBindingGate.isExternal(
                    principalType: principal.type, principalID: principal.id, organizationID: organizationID,
                    on: req.db)) == true
            else { continue }
            for place in gone {
                await CrossOrgBindingGate.recordCrossOrgEvent(
                    .crossOrgRevoke, principalType: principal.type, principalID: principal.id,
                    role: current.policy.permissions.joined(separator: ", "), node: place, req: req)
            }
        }
    }

    /// Whoever leaves an organization loses what its policies give them. A save that
    /// began before that must not give it back.
    private static func keepMembers(_ userIDs: Set<UUID>, of organizationID: UUID, on db: any Database) async throws {
        guard !userIDs.isEmpty else { return }
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Policy writes require a SQL database")
        }
        let kept = try await sql.raw(
            """
            SELECT id FROM user_organizations
            WHERE organization_id = \(bind: organizationID) AND user_id = ANY(\(bind: Array(userIDs)))
            ORDER BY id FOR KEY SHARE
            """
        ).all()
        guard kept.count == userIDs.count else {
            throw Abort(
                .conflict, reason: "Someone whom this policy names just left the organization. Load the names again")
        }
    }

    /// The policy as it was when the caller read it, held until the write is done.
    private static func locked(_ current: Current, on db: any Database) async throws -> AccessPolicy {
        let id = current.id
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Policy writes require a SQL database")
        }
        try await sql.raw("SELECT id FROM policies WHERE id = \(bind: id) FOR UPDATE").run()
        guard let policy = try await AccessPolicy.find(id, on: db) else {
            throw Abort(.notFound, reason: "Policy not found")
        }
        // Names also go without an edit, when somebody leaves or something is deleted.
        guard try await AccessPolicyStore.holdNames(of: id, on: sql), policy.revision == current.revision,
            try await AccessPolicyStore.names(of: [id], on: db)[id] == current.names
        else { throw Self.outdated }
        return policy
    }

    private static func requireWhole(_ current: Current, on db: any Database) async throws {
        guard try await AccessPolicyStore.isWhole(current.policy, current.names, on: db) else {
            throw Abort(
                .conflict,
                reason:
                    "A server with an older version of Strato took away part of what this policy gives, and saving it would give that back. Delete the policy and add a new one with what should stay"
            )
        }
    }

    private static var movedFolder: Abort {
        Abort(.conflict, reason: "The folders above changed in the meantime. Reload and try again.")
    }

    static var outdated: Abort {
        Abort(.conflict, reason: "Someone changed this policy after you opened it. Load it again")
    }

    private static func namingConflicts(_ name: String, _ write: () async throws -> Void) async throws {
        do {
            try await write()
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw nameTaken(name)
        }
    }

    // MARK: - Words

    private func describe(_ nodes: Set<IAMNode>) -> String {
        nodes.count == 1 ? "this \(nodes.first!.type.label)" : "\(nodes.count) of these places"
    }
}
