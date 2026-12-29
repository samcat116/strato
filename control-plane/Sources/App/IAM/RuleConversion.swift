import CedarPolicy
import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Turns custom roles, guardrails and custom policies into policies (#2011).
///
/// The parts of a rule that a policy has fields for go into them, and what is left
/// of its Cedar text becomes the condition. A rule that doesn't fit, such as one
/// that allows everybody, is left as it is, for an administrator to replace.
enum RuleConversion {
    /// One custom role, guardrail or custom policy.
    struct Rule: Hashable, Sendable {
        enum Kind: String, Sendable, CaseIterable {
            case role = "custom role"
            case guardrail = "guardrail"
            case policy = "custom policy"
        }

        let kind: Kind
        let id: UUID
        let name: String
    }

    enum Outcome: Sendable {
        /// A role's permissions go into the policies that use it.
        case copied(into: [UUID], permissions: [String], condition: String?)
        /// `about` is the place that the rule's text names, which can be inside the
        /// policy's.
        case policy(AccessPolicyDraft, about: IAMNode, organizationID: UUID, createdBy: UUID?)
        /// It decides nothing, so it is only removed.
        case nothing(String)
        case byHand(String)
    }

    struct Item: Sendable {
        let rule: Rule
        let outcome: Outcome
    }

    /// Why a rule isn't turned into a policy.
    private struct Unconvertible: Error {
        let outcome: Outcome
        static func byHand(_ reason: String) -> Unconvertible { .init(outcome: .byHand(reason)) }
        static func nothing(_ reason: String) -> Unconvertible { .init(outcome: .nothing(reason)) }
    }

    // MARK: - What each one becomes

    static func plan(on db: any Database) async throws -> [Item] {
        var items: [Item] = []
        // The Cedar text of what stays or becomes a policy.
        var texts: [(name: String, text: String)] = []
        for role in try await IAMRoleDefinition.query(on: db).filter(\.$managed == false).sort(\.$name).all() {
            let rule = Rule(kind: .role, id: try role.requireID(), name: role.name)
            items.append(try await item(rule) { try await outcome(of: role, id: rule.id, on: db) })
        }
        for guardrail in try await Guardrail.query(on: db).filter(\.$policyID == nil).sort(\.$name).all() {
            let rule = Rule(kind: .guardrail, id: try guardrail.requireID(), name: guardrail.name)
            items.append(try await item(rule) { try await outcome(of: guardrail, on: db) })
            if guardrail.authored, let text = guardrail.cedarText { texts.append((guardrail.name, text)) }
        }
        for policy in try await IAMPolicy.query(on: db).sort(\.$name).all() {
            let rule = Rule(kind: .policy, id: try policy.requireID(), name: policy.name)
            items.append(
                try await item(rule) {
                    try requireEnabled(policy.enabled)
                    return try await outcome(
                        ofText: policy.cedarText, setOn: policy.ownerNode, name: policy.name,
                        description: policy.description, createdBy: policy.createdBy, on: db)
                })
            texts.append((policy.name, policy.cedarText))
        }
        for policy in try await AccessPolicy.query(on: db).filter(\.$condition != nil).sort(\.$name).all() {
            texts.append((policy.name, whole(condition: policy.condition ?? "true")))
        }
        return items.map { keepingRole($0, askedAboutIn: texts) }
    }

    private static func whole(condition: String) -> String {
        "permit (principal, action, resource) when {\n\(condition)\n};"
    }

    /// A Cedar text can ask who has a role (`context.grants`). Without the role it
    /// wouldn't be valid, and a rule that isn't valid stops working, also one that
    /// blocks.
    private static func keepingRole(_ item: Item, askedAboutIn texts: [(name: String, text: String)]) -> Item {
        var texts = texts
        switch item.outcome {
        case .copied(_, _, let condition):
            if let condition { texts.append((item.rule.name, whole(condition: condition))) }
        case .nothing where item.rule.kind == .role: break
        default: return item
        }
        let id = item.rule.id
        let fields = [
            RoleDescriptor.grantsUsersField(id), RoleDescriptor.grantsGroupsField(id),
            RoleDescriptor.grantsServiceAccountsField(id), RoleDescriptor.grantsWorkloadsField(id),
        ]
        let asking = texts.first { _, text in
            // The parsed text has no comments, and spells every name out.
            let parsed = (try? CedarPolicy.Policy(text, id: "text").toJSON()) ?? text
            return fields.contains(where: parsed.contains)
        }
        guard let asking else { return item }
        return Item(
            rule: item.rule,
            outcome: .byHand(
                "The Cedar text of '\(asking.name)' asks who has it. Change that text first, and run this again"))
    }

    private static func item(_ rule: Rule, _ outcome: () async throws -> Outcome) async throws -> Item {
        do {
            return Item(rule: rule, outcome: try await outcome())
        } catch let error as Unconvertible {
            return Item(rule: rule, outcome: error.outcome)
        } catch let error as any AbortError {
            return Item(rule: rule, outcome: .byHand(error.reason))
        }
    }

    private static func requireEnabled(_ enabled: Bool) throws {
        guard enabled else {
            throw Unconvertible.byHand(
                "It is switched off, so it decides nothing. Delete it, or switch it on and run this again")
        }
    }

    // MARK: Custom roles

    private static func outcome(
        of role: IAMRoleDefinition, id: UUID, on db: any Database
    ) async throws -> Outcome {
        for provider in try await OIDCProvider.query(on: db).all()
        where provider.defaultRoleID == id || provider.roleMappingsArray.contains(where: { $0.roleID == id }) {
            throw Unconvertible.byHand(
                "The sign-in provider '\(provider.name)' gives it to people. Let the provider put them in a group, and add a policy for that group"
            )
        }
        guard
            try await OrganizationInvitation.query(on: db).filter(\.$roleID == id).filter(\.$expiresAt > Date())
                .count() == 0
        else {
            throw Unconvertible.byHand("An open invitation gives it. Withdraw the invitation, or wait for the answer")
        }
        guard try await RoleBinding.query(on: db).filter(\.$roleID == id).filter(\.$policyID == nil).count() == 0
        else {
            throw Unconvertible.byHand(
                "Some of its grants aren't policies yet. That takes about a minute; run this again")
        }

        let policies = try await AccessPolicy.query(on: db).filter(\.$customRoleID == id).all()
        let actions = try CedarPolicyInspector.inspect(cedarText: role.cedarText, roleID: id).actions
        guard !policies.isEmpty else {
            return .nothing("Nobody has it. It would allow \(actions.joined(separator: ", "))")
        }
        return .copied(
            into: try policies.map { try $0.requireID() }, permissions: actions,
            condition: try CedarPolicyInspector.condition(cedarText: role.cedarText, roleID: id))
    }

    // MARK: Guardrails

    private static func outcome(of guardrail: Guardrail, on db: any Database) async throws -> Outcome {
        try requireEnabled(guardrail.enabled)
        if guardrail.authored {
            guard let text = guardrail.cedarText else { throw Unconvertible.byHand("Its text is missing") }
            return try await outcome(
                ofText: text, setOn: guardrail.node, name: guardrail.name,
                description: guardrail.description, createdBy: guardrail.createdBy, on: db)
        }
        guard let place = guardrail.node, let organizationID = try await organization(of: place, on: db) else {
            throw Unconvertible.nothing("What it was set on is gone")
        }

        var conditions: [String] = []
        var who: Set<IAMPrincipal> = []
        switch try guardrail.principalMatch() {
        case .any: break
        case .user(let id): who = [.user(id)]
        case .group(let id): who = [IAMPrincipal(type: .group, id: id)]
        case .externalToOrganization:
            let organization = CedarEntityUID(type: .organization, id: organizationID).cedarLiteral
            conditions.append("!(principal is User && principal.memberOfOrgs.contains(\(organization)))")
        }
        if case .environment(let environment) = try guardrail.resourceMatch() {
            conditions.append(
                "resource has environment && resource.environment == \(CedarText.stringLiteral(environment))")
        }
        try await requireExisting(who, on: db)
        return .policy(
            draft(
                name: guardrail.name, description: guardrail.description, effect: .block,
                permissions: guardrail.actions, who: who, place: place, condition: joined(conditions)),
            about: place, organizationID: organizationID, createdBy: guardrail.createdBy)
    }

    // MARK: Cedar text

    /// The policy gets the place that the rule was set on, because whoever manages
    /// a policy's place can change it. When the text names a smaller one, that
    /// becomes part of the condition.
    private static func outcome(
        ofText text: String, setOn holder: IAMNode?, name: String, description: String?, createdBy: UUID?,
        on db: any Database
    ) async throws -> Outcome {
        let parts = try CedarAuthoredPolicyInspector.parts(cedarText: text)
        guard case .resource(let about, let placeCondition) = parts.resource else {
            throw Unconvertible.byHand("Its text doesn't name one place")
        }
        guard let organizationID = try await organization(of: about, on: db) else {
            throw Unconvertible.nothing("What it is about is gone")
        }
        guard let holder, try await IAMResourceTree.ancestors(of: about, on: db).contains(holder) else {
            throw Unconvertible.byHand("Its text names a place outside the one it was set on")
        }
        let effect: AccessPolicyEffect = parts.effect == .permit ? .allow : .block

        var conditions = [placeCondition].compactMap(\.self)
        if about != holder { conditions.insert("resource in \(about.cedarUID.cedarLiteral)", at: 0) }
        var who: Set<IAMPrincipal> = []
        switch parts.principal {
        case .everyone(let type):
            guard effect == .block else {
                throw Unconvertible.byHand("It allows everyone. A policy has to name who gets access")
            }
            if let type { conditions.append("principal is \(type)") }
        case .named(let principal, let type):
            who = [principal]
            if let type { conditions.append("principal is \(type)") }
        case .unreadable:
            throw Unconvertible.byHand("Its text names something that can't be a who")
        }
        try await requireExisting(who, on: db)

        let permissions: [String]
        switch parts.actions {
        case .all:
            guard effect == .block else {
                throw Unconvertible.byHand(
                    "It allows every permission, also ones that later versions add. Add a policy with 'admin' instead")
            }
            permissions = [PolicyPermission.everything.text]
        case .explicit(let actions):
            permissions = actions.subtracting(IAMRoleRegistry.retiredActions).sorted()
            guard !permissions.isEmpty else {
                throw Unconvertible.nothing("The permissions it lists don't exist any more")
            }
        case .unknown:
            throw Unconvertible.byHand("Its text lists permissions in a way that a policy can't")
        }
        conditions += parts.conditions
        return .policy(
            draft(
                name: name, description: description, effect: effect, permissions: permissions, who: who,
                place: holder, condition: joined(conditions)),
            about: about, organizationID: organizationID, createdBy: createdBy)
    }

    static func joined(_ conditions: [String]) -> String? {
        guard let first = conditions.first else { return nil }
        guard conditions.count > 1 else { return first }
        return conditions.map { "(\($0))" }.joined(separator: " &&\n")
    }

    private static func draft(
        name: String, description: String?, effect: AccessPolicyEffect, permissions: [String],
        who: Set<IAMPrincipal>, place: IAMNode, condition: String?
    ) -> AccessPolicyDraft {
        AccessPolicyDraft(
            name: AccessPolicyStore.slug(name, limit: 50),
            description: description.flatMap { $0.isEmpty ? nil : $0 } ?? name, effect: effect,
            permissions: permissions, everyone: who.isEmpty,
            names: AccessPolicyStore.Names(who: who, places: [place]), condition: condition)
    }

    private static func organization(of place: IAMNode, on db: any Database) async throws -> UUID? {
        let resolution = try await IAMResourceTree.resolve(place, on: db)
        guard resolution.leafResolved, let root = resolution.chain.last, root.type == .organization else { return nil }
        return root.id
    }

    private static func requireExisting(_ who: Set<IAMPrincipal>, on db: any Database) async throws {
        guard !who.isEmpty else { return }
        let names = try await IAMPrincipalNames.names(of: Array(who), on: db)
        guard who.contains(where: { names[$0] != nil }) else {
            throw Unconvertible.nothing("Whoever it names is gone")
        }
    }

    // MARK: - Converting

    struct Report: Sendable {
        let items: [Item]
        /// The policy that each guardrail and custom policy became.
        let names: [Rule: String]
        let compared: Int
        let differences: [RuleConversionCheck.Difference]
    }

    /// Takes back everything that a run without `apply` did.
    private struct Undo: Error {
        let report: Report
    }

    /// Converts every rule that can be, and compares who can do what before and
    /// after.
    ///
    /// The comparison needs the new policies to exist, so a run that only shows
    /// what would happen makes them too, and takes them back. Nothing is kept
    /// either when an answer differs.
    static func run(apply: Bool, app: Application) async throws -> Report {
        let (engine, logger) = (app.cedarEngine, app.logger)
        do {
            let report = try await PolicySetVersionService.withPolicySetChange(on: app.db) { db in
                if apply { try await holdRules(on: db) }
                let items = try await plan(on: db)
                let check = try await RuleConversionCheck(items: items, engine: engine, logger: logger, on: db)
                let names = try await convert(items, engine: engine, on: db)
                let differences = try await check.differences(engine: engine, logger: logger, on: db)
                let report = Report(items: items, names: names, compared: check.count, differences: differences)
                guard apply, differences.isEmpty else { throw Undo(report: report) }
                try await PolicySetVersionService.bump(reason: "older rules turned into policies", on: db)
                return report
            }
            await app.announcePolicySetChange()
            return report
        } catch let undo as Undo {
            return undo.report
        }
    }

    /// Nobody changes a rule or a policy until the transaction ends. Reading, and
    /// so every permission check, goes on.
    ///
    /// Whoever stores a role somewhere else, like an invitation or a sign-in
    /// provider, keeps its row first. The rows come before the tables here, because
    /// a grant takes them in that order.
    private static func holdRules(on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Converting rules requires a SQL database")
        }
        try await sql.raw("SELECT id FROM iam_roles WHERE NOT managed ORDER BY id FOR UPDATE").run()
        try await sql.raw(
            """
            LOCK TABLE iam_roles, iam_guardrails, iam_policies, policies, policy_entries, role_bindings
            IN SHARE ROW EXCLUSIVE MODE
            """
        ).run()
    }

    private static func convert(
        _ items: [Item], engine: any CedarEngine, on db: any Database
    ) async throws -> [Rule: String] {
        var made: [Rule: String] = [:]
        for item in items {
            switch item.outcome {
            case .byHand: continue
            case .nothing: break
            case .copied(let ids, let permissions, let condition):
                for policy in try await AccessPolicy.query(on: db).filter(\.$id ~~ ids).all() {
                    policy.permissions = permissions
                    policy.customRoleID = nil
                    policy.condition = condition
                    policy.revision += 1
                    try await policy.save(on: db)
                    // Not its names: an older server can have revoked a pair of them.
                    try await AccessPolicyStore.refreshRows(of: policy, on: db)
                }
            case .policy(let draft, _, let organizationID, let createdBy):
                let policy = AccessPolicy(
                    organizationID: organizationID,
                    name: try await freeName(draft.name, in: organizationID, on: db),
                    description: draft.description, effect: draft.effect, permissions: draft.permissions,
                    everyone: draft.everyone, condition: draft.condition, createdBy: createdBy)
                try await policy.create(on: db)
                try await AccessPolicyStore.insertNames(of: policy, draft.names, on: db)
                if draft.effect == .block {
                    try await PolicyBlockMirror.write(policy, names: draft.names, engine: engine, on: db)
                }
                made[item.rule] = policy.name
            }
            switch item.rule.kind {
            case .role: try await IAMRoleDefinition.query(on: db).filter(\.$id == item.rule.id).delete()
            case .guardrail: try await Guardrail.query(on: db).filter(\.$id == item.rule.id).delete()
            case .policy: try await IAMPolicy.query(on: db).filter(\.$id == item.rule.id).delete()
            }
        }
        return made
    }

    private static func freeName(_ wanted: String, in organizationID: UUID, on db: any Database) async throws -> String
    {
        // A policy's name can't look like an ID.
        let base = wanted.isEmpty || UUID(uuidString: wanted) != nil ? "converted-rule" : wanted
        let taken = Set(
            try await AccessPolicy.query(on: db).filter(\.$organizationID == organizationID).all().map(\.name))
        guard taken.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !taken.contains($0) } ?? base
    }
}

extension Application {
    private struct AcceptsOlderRulesKey: StorageKey {
        typealias Value = Bool
    }

    /// Whether custom roles, guardrails and custom policies can still be added.
    /// Never on a server: tests of the ones that exist turn it on to make some. It
    /// goes when those do.
    var acceptsOlderRules: Bool {
        get { storage[AcceptsOlderRulesKey.self] ?? false }
        set { storage[AcceptsOlderRulesKey.self] = newValue }
    }

    func requireAcceptsOlderRules(_ kind: RuleConversion.Rule.Kind) throws {
        guard acceptsOlderRules else {
            throw Abort(
                .gone,
                reason:
                    "A \(kind.rawValue) can't be added any more, because policies replace them. Add a policy instead (POST /api/policies). The ones you have keep working"
            )
        }
    }
}
