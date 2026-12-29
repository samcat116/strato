import CedarPolicy
import Foundation
import StratoShared
import Vapor

// IAM authored policies (issue #606): reading an authored policy's shape off
// its *parsed* Cedar text.
//
// An authored policy is freeform Cedar — permit or forbid, any principal, any
// conditions — so there is far less to enforce than a role. Two things are
// read here, both off Cedar's own EST rather than off the text, so a policy
// cannot say one thing to the evaluator and another to containment or who-can:
//
//   - its **effect** (`permit`/`forbid`), stored so the catalog, who-can, and
//     the UI can label it without re-parsing; and
//   - its **resource scope** — the concrete entity the policy is confined to,
//     which `PolicyStore` walks up the tree to prove is inside the owner's
//     subtree (structural containment, v1). Formal symcc-based analysis is
//     #484's follow-up.
//
// Who-can and the write-time self-lock check both treat an unknown action
// scope as a possible match.

/// The concrete entity an authored policy's resource scope names — `resource
/// == X` or `resource in X`. Containment is checked against this.
struct AuthoredResourceScope: Equatable, Sendable {
    let type: CedarEntityType
    let id: UUID
}

/// What an authored policy's action scope enumerates, as far as who-can can
/// tell from the text alone.
enum AuthoredActionScope: Equatable, Sendable {
    /// Unscoped `action` — every action.
    case all
    /// An explicit `==`/`in` list of registry actions.
    case explicit(Set<String>)
    /// A scope that cannot be enumerated from the text — an action-group
    /// reference, or anything the parser rendered in a shape we do not read.
    /// Who-can treats these as a possible match rather than guessing.
    case unknown
}

/// An authored policy's shape, read off its EST.
struct AuthoredPolicyShape: Equatable, Sendable {
    let effect: IAMPolicyEffect
    /// The concrete resource the policy is confined to, or nil when the scope
    /// is unconstrained (`resource`), a bare type (`resource is VM`), or names
    /// something that is not a resolvable entity.
    let resourceScope: AuthoredResourceScope?
    /// The concrete principal a `permit` grants to, when the scope names one by
    /// `==`/`in`, or nil for the unconstrained `principal`, a bare `principal
    /// is T`, or a non-resolvable reference. Used to decide whether authoring
    /// the policy is a cross-org grant (see the `iam:grantExternal` gate).
    let principalScope: AuthoredResourceScope?
    /// The entity type the principal scope names, by `==`/`in` or by `is`, or
    /// nil for the unconstrained `principal`. Lets a reader tell a policy for
    /// people from one that a machine can match.
    let principalEntityType: String?
    let actionScope: AuthoredActionScope
    /// Whether the principal scope is anything other than the unconstrained
    /// `principal` (`==`/`in`/`is`). Read for the authored-guardrail self-lock
    /// check (#610), which refuses an *unconditional* forbid that could reach
    /// `iam:setPolicy` for everyone.
    let principalConstrained: Bool
    /// Whether the policy carries any when/unless conditions.
    let hasConditions: Bool

    /// Structural check shared by authored policies and guardrails. Conditions
    /// are outside this check. Their presence alone does not prove recoverability,
    /// which is why the admins above can always remove a rule
    /// (`Request.requireRuleAdministration`).
    var unconditionallyForbidsPolicyAdministration: Bool {
        effect == .forbid && !principalConstrained && !hasConditions
            && actionScope.couldMatch(GuardrailStore.policyWriteAction)
    }
}

/// Why a piece of authored-policy text is not usable as a policy. Every case
/// is a `400`: policy text is request input, and text that cannot be compiled
/// or does not stay inside its owner is malformed, not forbidden.
enum CedarAuthoredPolicyTextError: Error, AbortError, Equatable {
    case unparseable(String)
    case unknownEffect(String)
    case noncanonicalUUID(String)

    var status: HTTPResponseStatus { .badRequest }

    var reason: String {
        switch self {
        case .unparseable(let detail):
            return "The policy's Cedar text is not a single parseable policy: \(detail)"
        case .noncanonicalUUID(let id):
            return "Cedar entity UUIDs must be lowercase. Use '\(id.lowercased())' instead of '\(id)'."
        case .unknownEffect(let effect):
            return "A policy's effect must be `permit` or `forbid`; '\(effect)' is neither."
        }
    }
}

/// Parses authored-policy text and reads its shape off Cedar's EST.
enum CedarAuthoredPolicyInspector {

    /// Parse `cedarText` as a single policy and read its effect, resource
    /// scope, and (best-effort) action scope.
    ///
    /// Validate UUID spelling on writes only. Read paths must still describe
    /// existing policies, including ones with a mixed-case literal in a condition.
    static func describe(
        cedarText: String, policyID: String, forWrite: Bool = false
    ) throws -> AuthoredPolicyShape {
        let est = try parse(cedarText, policyID: policyID)
        if forWrite {
            try validateEntityIDs(est)
        }

        let effectString = est["effect"]?.stringValue ?? "unknown"
        guard let effect = IAMPolicyEffect(rawValue: effectString) else {
            throw CedarAuthoredPolicyTextError.unknownEffect(effectString)
        }

        return AuthoredPolicyShape(
            effect: effect,
            resourceScope: resourceScope(est),
            principalScope: principalScope(est),
            principalEntityType: principalEntityType(est),
            actionScope: actionScope(est),
            principalConstrained: principalConstrained(est),
            hasConditions: hasConditions(est)
        )
    }

    /// The label keys a policy reads off a resource or off the labels a request
    /// asks for: the ones to lock, so that nobody relabels their way around it
    /// (#1842). A key that the text works out rather than names isn't found.
    static func labelKeys(cedarText: String) throws -> Set<String> {
        guard mayReadLabels(cedarText) else { return [] }
        var keys: Set<String> = []
        func collect(_ value: JSONValue) {
            if let items = value.arrayValue { items.forEach(collect) }
            guard let fields = value.objectValue else { return }
            for (name, field) in fields {
                collect(field)
                guard name == "hasTag" || name == "getTag", let call = field.objectValue,
                    call["left"]?.objectValue?["Var"]?.stringValue != "principal",
                    let key = call["right"]?.objectValue?["Value"]?.stringValue
                else { continue }
                keys.insert(key)
            }
        }
        collect(.object(try parse(cedarText, policyID: "labels")))
        return keys
    }

    /// The same for a condition that is stored without a policy around it.
    static func labelKeys(condition: String) throws -> Set<String> {
        guard mayReadLabels(condition) else { return [] }
        return try labelKeys(cedarText: "permit (principal, action, resource) when {\n\(condition)\n};")
    }

    /// Whether parsing the text is worth it: these names have no other spelling.
    private static func mayReadLabels(_ text: String) -> Bool {
        text.contains("hasTag") || text.contains("getTag")
    }

    /// The principal a `principal == X` / `principal in X` scope names, or nil
    /// for the unconstrained `principal` or a bare `principal is T` (both of
    /// which reach principals across orgs, and are handled by the caller as
    /// "not a single, resolvable principal"). Mirrors `resourceScope`.
    private static func principalScope(_ est: [String: JSONValue]) -> AuthoredResourceScope? {
        guard let scope = est["principal"]?.objectValue, let op = scope["op"]?.stringValue else {
            return nil
        }
        switch op {
        case "==", "in":
            return entityScope(scope["entity"])
        default:
            return nil
        }
    }

    private static func principalEntityType(_ est: [String: JSONValue]) -> String? {
        guard let scope = est["principal"]?.objectValue else { return nil }
        return scope["entity_type"]?.stringValue ?? scope["entity"]?.objectValue?["type"]?.stringValue
    }

    /// Whether the principal scope is constrained at all — anything other than
    /// the unconstrained `principal` (EST op `All`).
    private static func principalConstrained(_ est: [String: JSONValue]) -> Bool {
        guard let scope = est["principal"]?.objectValue, let op = scope["op"]?.stringValue else {
            // An unreadable principal scope is treated as constrained: the
            // self-lock check errs toward *allowing* the write, and only the
            // clearly-unconstrained form should trip it.
            return true
        }
        return op != "All"
    }

    /// Whether the policy carries any `when`/`unless` conditions.
    private static func hasConditions(_ est: [String: JSONValue]) -> Bool {
        guard let conditions = est["conditions"]?.arrayValue else { return false }
        return !conditions.isEmpty
    }

    // MARK: - Parsing

    /// The policy's EST (Cedar's JSON policy format) as the same
    /// version-tolerant JSON tree used by `CedarPolicyInspector`. The EST stays
    /// open to unknown nodes while the fields used here have checked types.
    private static func parse(_ cedarText: String, policyID: String) throws -> [String: JSONValue] {
        let policy: CedarPolicy.Policy
        do {
            // Text holding more than one policy fails here — `Policy` parses
            // exactly one.
            policy = try CedarPolicy.Policy(cedarText, id: policyID)
        } catch {
            throw CedarAuthoredPolicyTextError.unparseable("\(error)")
        }
        do {
            let json = try policy.toJSON()
            guard let est = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)).objectValue else {
                throw CedarAuthoredPolicyTextError.unparseable("the policy did not render as a JSON object")
            }
            return est
        } catch let error as CedarAuthoredPolicyTextError {
            throw error
        } catch {
            throw CedarAuthoredPolicyTextError.unparseable("\(error)")
        }
    }

    // MARK: - Entity literals

    /// Scope entities, action lists and entity values inside expressions all
    /// contain the same type/id pair. Visit the parsed tree so escaped strings
    /// are decoded and comments, annotations and ordinary strings stay inert.
    private static func visitEntities(
        _ value: JSONValue, entity: Bool = false, _ visit: (String, String) throws -> Void
    ) rethrows {
        switch value {
        case .object(let object):
            if entity, let type = object["type"]?.stringValue, let id = object["id"]?.stringValue {
                try visit(type, id)
                return
            }
            for (key, child) in object {
                let isEntity = key == "entity" || key == "entities" || key == "__entity"
                try visitEntities(child, entity: isEntity, visit)
            }
        case .array(let array):
            for child in array { try visitEntities(child, entity: entity, visit) }
        default:
            break
        }
    }

    static func validateEntityIDs(_ est: [String: JSONValue]) throws {
        try visitEntities(.object(est)) { _, id in
            if UUID(uuidString: id) != nil, id != id.lowercased() {
                throw CedarAuthoredPolicyTextError.noncanonicalUUID(id)
            }
        }
    }

    // MARK: - Taking a text apart

    /// A text as the fields of a policy (#2011). Together they say what it says.
    struct Parts: Equatable, Sendable {
        enum Principal: Equatable, Sendable {
            /// Everyone, or every principal of one Cedar type.
            case everyone(only: String?)
            case named(IAMPrincipal, only: String?)
            case unreadable
        }

        enum Resource: Equatable, Sendable {
            /// A place with what is in it, and what the text says about it beyond that.
            case resource(IAMNode, condition: String?)
            case unreadable
        }

        let effect: IAMPolicyEffect
        let principal: Principal
        let actions: AuthoredActionScope
        let resource: Resource
        /// One Cedar expression for each `when` and `unless`.
        let conditions: [String]
    }

    static func parts(cedarText: String) throws -> Parts {
        let est = try parse(cedarText, policyID: "parts")
        guard let effect = est["effect"]?.stringValue.flatMap(IAMPolicyEffect.init(rawValue:)) else {
            throw CedarAuthoredPolicyTextError.unknownEffect(est["effect"]?.stringValue ?? "unknown")
        }
        return Parts(
            effect: effect, principal: principalPart(est), actions: actionScope(est), resource: resourcePart(est),
            conditions: try conditions(est))
    }

    private static func principalPart(_ est: [String: JSONValue]) -> Parts.Principal {
        guard let scope = est["principal"]?.objectValue, let op = scope["op"]?.stringValue else { return .unreadable }
        let only = op == "is" ? scope["entity_type"]?.stringValue : nil
        let named = op == "is" ? scope["in"]?.objectValue?["entity"] : scope["entity"]
        switch op {
        case "All": return .everyone(only: nil)
        case "is" where scope["in"] == nil: return only.map { .everyone(only: $0) } ?? .unreadable
        case "==", "in", "is":
            guard let entity = entityScope(named), let type = entity.type.principalType else { return .unreadable }
            // Nobody acts as a group, so this would match nobody.
            if op == "==", type == .group { return .unreadable }
            return .named(IAMPrincipal(type: type, id: entity.id), only: only)
        default: return .unreadable
        }
    }

    private static func resourcePart(_ est: [String: JSONValue]) -> Parts.Resource {
        guard let entity = resourceScope(est), let type = entity.type.nodeType else { return .unreadable }
        let op = est["resource"]?.objectValue?["op"]?.stringValue
        // A policy covers what is in its place too, which `==` doesn't.
        let isWhole = op != "==" || CedarSchemaBuilder.descendantTypes(of: entity.type) == [entity.type]
        return .resource(
            IAMNode(type: type, id: entity.id),
            condition: op == "is" || !isWhole ? resourceCondition(est, within: false) : nil)
    }

    /// What a text's resource scope asks for, as an expression. Nil when it asks
    /// for nothing.
    ///
    /// - Parameter within: whether to say what the resource must be in, which a
    ///   policy has a field for.
    static func resourceCondition(_ est: [String: JSONValue], within: Bool = true) -> String? {
        guard let scope = est["resource"]?.objectValue, let op = scope["op"]?.stringValue else { return nil }
        func literal(_ entity: JSONValue?) -> String {
            let (type, id) = (entity?.objectValue?["type"]?.stringValue, entity?.objectValue?["id"]?.stringValue)
            return "\(type ?? "")::\(CedarText.stringLiteral(id ?? ""))"
        }
        switch op {
        case "==": return "resource == \(literal(scope["entity"]))"
        case "in": return within ? "resource in \(literal(scope["entity"]))" : nil
        case "is":
            let type = "resource is \(scope["entity_type"]?.stringValue ?? "")"
            guard within, let container = scope["in"]?.objectValue?["entity"] else { return type }
            return "\(type) in \(literal(container))"
        default: return nil
        }
    }

    /// Each `when` and `unless` of a text as an expression that must hold.
    static func conditions(_ est: [String: JSONValue]) throws -> [String] {
        try (est["conditions"]?.arrayValue ?? []).map { clause in
            guard let kind = clause.objectValue?["kind"]?.stringValue, let body = clause.objectValue?["body"] else {
                throw CedarAuthoredPolicyTextError.unparseable("a condition can't be read")
            }
            let text = try expression(body)
            return kind == "unless" ? "!(\(text))" : text
        }
    }

    /// The Cedar text of one expression. Cedar only writes whole policies, so this
    /// has it write one and takes the frame off.
    private static func expression(_ body: JSONValue) throws -> String {
        let everything = JSONValue.object(["op": .string("All")])
        let policy = JSONValue.object([
            "effect": .string("permit"), "principal": everything, "action": everything, "resource": everything,
            "conditions": .array([.object(["kind": .string("when"), "body": body])]),
        ])
        let (start, end) = ("permit(principal, action, resource) when { ", " };")
        do {
            let json = String(decoding: try JSONEncoder().encode(policy), as: UTF8.self)
            let text = try CedarPolicy.Policy.fromJSON(json, id: "expression").text
            guard text.hasPrefix(start), text.hasSuffix(end) else {
                throw CedarAuthoredPolicyTextError.unparseable("a condition can't be written as text")
            }
            return String(text.dropFirst(start.count).dropLast(end.count))
        } catch let error as CedarError {
            throw CedarAuthoredPolicyTextError.unparseable("\(error)")
        }
    }

    /// A transfer must account for references to individual resources too.
    static func referencedNodes(cedarText: String, policyID: String) throws -> Set<IAMNode> {
        let est = try parse(cedarText, policyID: policyID)
        var nodes = Set<IAMNode>()
        visitEntities(.object(est)) { type, id in
            if let nodeType = CedarEntityType(rawValue: type)?.nodeType, let uuid = UUID(uuidString: id) {
                nodes.insert(IAMNode(type: nodeType, id: uuid))
            }
        }
        return nodes
    }

    /// The actions that a parsed policy speaks of by name, wherever it does.
    static func namedActions(in policy: CedarPolicy.Policy) throws -> Set<String> {
        var actions = Set<String>()
        visitEntities(try JSONDecoder().decode(JSONValue.self, from: Data(policy.toJSON().utf8))) { type, id in
            if type == "Action" { actions.insert(id) }
        }
        return actions
    }

    // MARK: - Resource scope

    /// The concrete entity the resource scope names, or nil when it names no
    /// single entity.
    ///
    /// `resource == X` and `resource in X` both confine the policy to X's
    /// subtree; `resource is T in X` does too, through its `in` clause. A bare
    /// `resource` or `resource is T` confines nothing — it reaches every
    /// resource of a type, across orgs — so it has no containment entity and a
    /// write against it is refused.
    private static func resourceScope(_ est: [String: JSONValue]) -> AuthoredResourceScope? {
        guard let scope = est["resource"]?.objectValue, let op = scope["op"]?.stringValue else {
            return nil
        }
        switch op {
        case "==", "in":
            return entityScope(scope["entity"])
        case "is":
            // `resource is T in X` — the `in` clause carries the containment
            // entity; `resource is T` alone does not.
            if let inClause = scope["in"]?.objectValue {
                return entityScope(inClause["entity"])
            }
            return nil
        default:
            return nil
        }
    }

    /// An `AuthoredResourceScope` from an EST entity reference, or nil when the
    /// reference is missing, names an unknown type, or carries a non-UUID id.
    private static func entityScope(_ value: JSONValue?) -> AuthoredResourceScope? {
        guard let entity = value?.objectValue,
            let typeString = entity["type"]?.stringValue,
            let type = CedarEntityType(rawValue: typeString),
            let idString = entity["id"]?.stringValue,
            let id = UUID(uuidString: idString)
        else { return nil }
        return AuthoredResourceScope(type: type, id: id)
    }

    // MARK: - Action scope

    /// The action scope, as far as who-can can read it. Never throws — an
    /// unreadable shape is `.unknown`, which who-can treats as "might match".
    private static func actionScope(_ est: [String: JSONValue]) -> AuthoredActionScope {
        guard let scope = est["action"]?.objectValue, let op = scope["op"]?.stringValue else {
            return .unknown
        }
        switch op {
        case "All":
            return .all
        case "==":
            guard let id = actionID(scope["entity"]) else { return .unknown }
            return classify([id])
        case "in":
            if let values = scope["entities"]?.arrayValue {
                let entities = values.compactMap(\.objectValue)
                guard entities.count == values.count else { return .unknown }
                let ids = entities.compactMap { actionID($0) }
                guard ids.count == entities.count else { return .unknown }
                return classify(ids)
            }
            // `action in Action::"x"` collapses to the singular entity form and
            // is indistinguishable from an action-group reference by shape — so
            // an id we do not recognize as a registry action is `.unknown`.
            guard let id = actionID(scope["entity"]) else { return .unknown }
            return classify([id])
        default:
            return .unknown
        }
    }

    /// A `[String]` of action ids becomes `.explicit` only when every id is a
    /// declared action, retired ones included: a policy that lists `vm:read`
    /// beside a retired action is still fully understood. Any other id (an
    /// action group, or a stale action) makes the whole scope `.unknown`, so who-can never reports a
    /// non-match it cannot be sure of.
    private static func classify(_ ids: [String]) -> AuthoredActionScope {
        for id in ids where !IAMRoleRegistry.declaredActions.contains(id) {
            return .unknown
        }
        return .explicit(Set(ids))
    }

    /// The id of an `Action::"…"` reference; nil for a reference to anything
    /// else.
    private static func actionID(_ value: JSONValue?) -> String? {
        guard let entity = value?.objectValue, entity["type"]?.stringValue == "Action" else {
            return nil
        }
        return entity["id"]?.stringValue
    }

    private static func actionID(_ entity: [String: JSONValue]) -> String? {
        actionID(.object(entity))
    }
}

extension AuthoredActionScope {
    /// Whether this scope could cover `action`. `.unknown` answers `true` — the
    /// honest best-effort answer when the text cannot be enumerated.
    func couldMatch(_ action: String) -> Bool {
        switch self {
        case .all, .unknown:
            return true
        case .explicit(let actions):
            return IAMRoleRegistry.covers(actions, action)
        }
    }
}
