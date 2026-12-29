import Fluent
import Foundation
import Vapor

/// Why a check came out the way it did, in terms somebody can act on (#2038):
/// which permission it was about, and which policies decided.
struct AccessExplanation: Content, Equatable {
    enum Cause: String, Codable, Sendable {
        /// At least one policy allows it, and nothing blocks it.
        case policy
        /// Everyone in the organization may do it.
        case membership
        /// Allowed because the caller is a system administrator, or refused
        /// because only one of those may do it.
        case systemAdministrator = "system_administrator"
        case noPolicy = "no_policy"
        /// A policy or guardrail forbids it, whatever others allow.
        case blocked
        /// The API key or CLI session doesn't cover it.
        case credential
        /// The account is disabled or gone, so none of its access counts.
        case inactive
    }

    struct Rule: Content, Hashable {
        enum Kind: String, Codable, Sendable {
            case policy
            case guardrail
            /// Cedar text from the custom policies page.
            case customPolicy = "custom_policy"
        }

        let kind: Kind
        let id: UUID
        let name: String
    }

    let permission: String
    let cause: Cause
    /// The policies that allow or block it. Empty for a reader who may not read
    /// the policies there.
    var policies: [Rule] = []

    /// Nil when Strato's own rules forbid it. The one that does keeps an agent's
    /// other tenants to itself, so there is nothing to say.
    ///
    /// - Parameter naming: whether the reader may read the policies at the place
    ///   that was asked about. Every policy that decides there is set there or above.
    static func of(
        _ decision: CedarCheckDecision, action: String, naming: Bool, on db: any Database
    ) async throws -> AccessExplanation? {
        let ids = decision.determiningPolicyIDs
        guard decision.allowed || !ids.contains(where: { $0.hasPrefix("platform-") }) else { return nil }
        let cause: Cause =
            if ids.contains(CedarCheckDecision.credentialRestrictionPolicyID) {
                .credential
            } else if !decision.allowed {
                ids.isEmpty ? .noPolicy : .blocked
            } else if ids.contains("platform-system-admin") {
                .systemAdministrator
            } else {
                ids == ["org-membership"] ? .membership : .policy
            }
        guard naming, cause == .policy || cause == .blocked else {
            return AccessExplanation(permission: action, cause: cause)
        }
        return AccessExplanation(permission: action, cause: cause, policies: try await rules(ids, on: db))
    }

    /// The rows behind the IDs a decision names.
    private static func rules(_ ids: [String], on db: any Database) async throws -> [Rule] {
        func named(_ prefix: String) -> [UUID] {
            ids.filter { $0.hasPrefix(prefix) }.compactMap { UUID(uuidString: String($0.dropFirst(prefix.count))) }
        }
        let policies = named("policy-")
        let guardrails = named("guardrail-")
        var rules: [Rule] = []
        if !policies.isEmpty {
            rules += try await AccessPolicy.query(on: db).filter(\.$id ~~ policies).all()
                .map { Rule(kind: .policy, id: try $0.requireID(), name: $0.name) }
            rules += try await IAMPolicy.query(on: db).filter(\.$id ~~ policies).all()
                .map { Rule(kind: .customPolicy, id: try $0.requireID(), name: $0.name) }
        }
        if !guardrails.isEmpty {
            rules += try await Guardrail.query(on: db).filter(\.$id ~~ guardrails).all()
                .map { Rule(kind: .guardrail, id: try $0.requireID(), name: $0.name) }
        }
        return rules.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
    }
}

/// A 403 that says which permission was missing, and why.
struct PermissionRefusal: AbortError {
    var status: HTTPResponseStatus { .forbidden }
    let reason: String
    /// Nil when the caller may not know that the resource exists. A client then
    /// gets the reason and nothing else.
    let explanation: AccessExplanation?
}

extension Request {
    /// The error for a check that said no.
    ///
    /// Whoever may not see `node` gets `general`, so that a refusal never
    /// confirms what is there. What the caller's own credential covers is theirs
    /// to know, so that is said either way.
    ///
    /// - Parameters:
    ///   - hint: a sentence for after the explanation, with a way out.
    ///   - known: the decision, if the check didn't go through `can`.
    func refusal(
        of action: String, on node: IAMNode, _ general: String, hint: String? = nil,
        decision known: CedarCheckDecision? = nil
    ) async throws -> PermissionRefusal {
        // Answered from the request's memo when the caller has just asked it.
        let decision =
            if let known { known } else { try await self.decision(action, on: node) }
        do {
            return try await explained(decision, action: action, node: node, hint: hint)
                ?? PermissionRefusal(reason: general, explanation: nil)
        } catch {
            // The refusal stands without its explanation.
            logger.error("Explaining a refusal failed", metadata: ["error": .string(String(reflecting: error))])
            return PermissionRefusal(reason: general, explanation: nil)
        }
    }

    private func explained(
        _ decision: CedarCheckDecision, action: String, node: IAMNode, hint: String?
    ) async throws -> PermissionRefusal? {
        guard let explanation = try await explanation(of: decision, action: action, node: node) else { return nil }
        let place =
            if explanation.cause == .credential {
                ""
            } else {
                " on the \(node.type.label)"
                    + (try await IAMNodeNames.names(of: [node], on: db)[node].map { " \($0)" } ?? "")
            }
        let why: String
        switch explanation.cause {
        case .credential:
            let credential = iamAuthState.credential?.kind == .cliSession ? "CLI session" : "API key"
            let here = iamAuthState.restriction.permits(action: action) ? " here" : ""
            why = "your \(credential) doesn't cover that\(here)"
        case .blocked:
            let names = explanation.policies.map { rule in
                "the \(rule.kind == .guardrail ? "guardrail" : "policy") '\(rule.name)'"
            }
            why =
                names.isEmpty
                ? "a policy blocks that. The admins of that place can help"
                : "\(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) \(names.count == 1 ? "blocks" : "block") that"
        default:
            why =
                IAMRoleRegistry.systemAdminOnlyActions.contains(action)
                ? "no policy gives you that. Only a system administrator can allow it" : "no policy gives you that"
        }
        return PermissionRefusal(
            reason: "This takes \(action)\(place), and \(why).\(hint.map { " \($0)" } ?? "")", explanation: explanation)
    }

    /// What this request's caller may know about a decision on `node`, or nil
    /// when that is nothing.
    func explanation(
        of decision: CedarCheckDecision, action: String, node: IAMNode
    ) async throws -> AccessExplanation? {
        if decision.determiningPolicyIDs.contains(CedarCheckDecision.credentialRestrictionPolicyID) {
            return try await .of(decision, action: action, naming: false, on: db)
        }
        if !decision.allowed {
            let read = node.type.readAction
            guard action != read, try await !wouldAllow(read, on: [node], state: iamAuthState).isEmpty else {
                return nil
            }
        }
        let naming = try await !ruleAdministration(of: [node], write: false, asking: wouldAllow).isEmpty
        return try await .of(decision, action: action, naming: naming, on: db)
    }

    /// `canFilter` without a row in the decision log. Those rows are for what the
    /// caller tried, and this is only for wording an answer.
    private func wouldAllow(
        _ action: String, on nodes: [IAMNode], state: IAMRequestAuthState
    ) async throws -> Set<IAMNode> {
        let principal = try requireActingPrincipal()
        let decisions = try await IAMDecisionEngine.decide(
            nodes.map { IAMCheckTarget(principal: principal, node: $0) }, action: action,
            built: IAMDecisionEngine.compiledSet(application), cache: iamCache,
            restriction: state.restriction, on: db)
        return Set(decisions.filter { $0.value.verdict.allowed }.map(\.key.node))
    }
}
