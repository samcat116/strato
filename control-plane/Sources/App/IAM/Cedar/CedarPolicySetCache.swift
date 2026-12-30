import Fluent
import Foundation
import Vapor

// IAM phase 3 (issue #480): the per-replica compiled policy set.
//
// Keyed by the policy-set version (#479) and invalidated exactly the way the
// design prescribes: the `policy-set:version` Valkey broadcast is the fast
// path, the 30s periodic re-read is the backstop, and both arrive here through
// `PolicySetVersionCache.onVersionChange` — this cache adds no invalidation
// machinery of its own. Bindings are read per-request by the entity-slice
// loader, so grant/revoke correctly invalidates nothing.

/// The seam where the Cedar engine plugs in.
///
/// The production engine is `SwiftCedarEngine` (samcat116/swift-cedar,
/// wrapping the cedar-policy crate via UniFFI, with prebuilt binaries for
/// Linux and Apple since v0.1.0). The protocol remains so tests can inject
/// failing or canned engines without touching assembly or invalidation.
protocol CedarEngine: Sendable {
    /// Parse and validate the schema and policy set into an evaluatable
    /// artifact. Throwing keeps the cache on its previous set.
    func compile(schemaText: String, policies: [CedarPolicySource]) throws -> any CedarCompiledPolicySet

    /// Parse and validate a single policy against the schema; nil when it is
    /// good, the reason otherwise. Cedar validation is per-policy, so this is
    /// how the cache pre-screens the conditions of policies and drops a
    /// bad one loudly instead of letting it freeze the whole set on its stale
    /// previous build — e.g. one that names an action an upgrade removed from
    /// the registry.
    func policyIssue(schemaText: String, policy: CedarPolicySource) -> String?
}

extension CedarEngine {
    /// Engines that cannot screen individually (test fakes) skip nothing; the
    /// full-set compile stays the backstop.
    func policyIssue(schemaText: String, policy: CedarPolicySource) -> String? { nil }
}

/// One evaluated authorization decision from the compiled set.
struct CedarCheckDecision: Equatable, Sendable {
    /// The `@id` of the tier-1 forbid that enforces a credential's restriction
    /// (STR-115). One constant: the assembler emits it, `tier` attributes it,
    /// and the decision-log rows for the few surfaces the evaluator does not
    /// gate borrow its tier name.
    static let credentialRestrictionPolicyID = "credential-restriction"
    /// The tier name a credential-restriction denial is attributed to.
    static let credentialTier = "credential"

    let allowed: Bool
    /// Ids of the policies that determined the decision — the assembler's
    /// `@id`s (`policy-<id>`, `platform-system-admin`, …),
    /// which is what lets a decision log name what decided.
    let determiningPolicyIDs: [String]
    /// Evaluation errors Cedar encountered. Non-empty does not imply deny;
    /// Cedar skips policies that error.
    let evaluationErrors: [String]

    /// The tier (docs/architecture/iam.md) that produced this decision,
    /// derived from the determining policy ids: `platform` for what is built in,
    /// `policy` for a policy on either side of the decision, `credential` for a
    /// login or key that is too narrow (STR-115), and `default-deny` when nothing
    /// decided. The credential comes first, because without it the same person
    /// might be allowed. All IDs are always in `determining_policies`, so nothing
    /// is lost.
    ///
    /// Decisions that an earlier version logged can also say `guardrail` and `grant`.
    var tier: String {
        if determiningPolicyIDs.contains(Self.credentialRestrictionPolicyID) { return Self.credentialTier }
        if allowed, determiningPolicyIDs.contains(where: { $0.hasPrefix("platform-") || $0 == "org-membership" }) {
            return "platform"
        }
        if determiningPolicyIDs.contains(where: { $0.hasPrefix(AccessPolicy.decisionIDPrefix) }) { return "policy" }
        return allowed ? "unknown" : "default-deny"
    }

    /// Whether a rule forbids it, rather than nobody having allowed it or the
    /// credential being too narrow.
    var isBlocked: Bool {
        !allowed && determiningPolicyIDs.contains { $0 != Self.credentialRestrictionPolicyID }
    }
}

/// A compiled artifact ready to evaluate checks: with the real engine, parsed
/// `Schema` + `PolicySet` handles behind `isAuthorized`.
protocol CedarCompiledPolicySet: Sendable {
    /// Evaluate one check against the compiled set. `context` is the full
    /// request context (the slice's `baseContextValue`); `entitiesJSON` is the
    /// slice's entity store in Cedar's entities JSON format.
    func authorize(
        principal: CedarEntityUID,
        action: String,
        resource: CedarEntityUID,
        context: CedarValue,
        entitiesJSON: String
    ) throws -> CedarCheckDecision
}

/// This replica's compiled Cedar policy set.
actor CedarPolicySetCache {

    struct Built: Sendable {
        /// The policy-set version this build reflects — stamped into decision
        /// logs (#481) so a logged decision names the policy set that made it.
        let version: Int
        let schemaText: String
        /// The fixed policies followed by those with a condition.
        let policyText: String
        /// The policies whose condition this build can decide (#2002). A policy
        /// with a condition that isn't here can't be evaluated: see
        /// `CedarPolicyMatches`.
        let conditionalPolicies: [UUID: ConditionalPolicyDescriptor]
        let artifact: any CedarCompiledPolicySet
        let builtAt: Date
    }

    private let engine: any CedarEngine
    private let logger: Logger
    private(set) var current: Built?

    init(engine: any CedarEngine = SwiftCedarEngine(), logger: Logger) {
        self.engine = engine
        self.logger = logger
    }

    /// Rebuild only when the cached set is not already at `version` — the
    /// idempotent form the periodic refresh drives, cheap on the every-30s
    /// tick where nothing changed.
    ///
    /// This is also the retry path: `PolicySetVersionCache` advances its
    /// version *before* listeners run, so after a failed rebuild no further
    /// version *change* is coming — the level-triggered refresh hook keeps
    /// calling here until the build lands.
    func reconcile(version: Int, on db: any Database) async {
        guard current?.version != version else { return }
        await rebuild(version: version, on: db)
    }

    /// Rebuild for `version`. On failure the previous set stays: a stale
    /// policy set converges on the next nudge or periodic re-read (via
    /// `reconcile`), whereas an empty one would deny everything.
    func rebuild(version: Int, on db: any Database) async {
        do {
            let schemaText = CedarSchemaBuilder.schemaText()

            // Policies with a condition (#2002). The rest are data and never get here.
            var conditionalPolicies: [ConditionalPolicyDescriptor] = []
            for policy in try await ConditionalPolicyDescriptor.all(on: db) {
                guard let issue = engine.policyIssue(schemaText: schemaText, policy: policy.source) else {
                    conditionalPolicies.append(policy)
                    continue
                }
                if policy.callers.contains(.user), policy.callers.count > 1 {
                    let ofPeople = policy.askingOnlyAboutPeople
                    if engine.policyIssue(schemaText: schemaText, policy: ofPeople.source) == nil {
                        conditionalPolicies.append(ofPeople)
                        continue
                    }
                }
                logger.error(
                    policy.effect == .allow
                        ? "The condition of a policy can't be compiled; the policy gives nothing"
                        : "The condition of a policy can't be compiled; the policy blocks without it",
                    metadata: [
                        "policy_id": .string(policy.id.uuidString),
                        "policy_name": .string(policy.name),
                        "reason": .string(issue),
                    ])
            }
            let policies = CedarPolicyAssembler.staticPolicies + conditionalPolicies.map(\.source)
            current = Built(
                version: version,
                schemaText: schemaText,
                policyText: policies.map(\.text).joined(separator: "\n\n") + "\n",
                conditionalPolicies: Dictionary(uniqueKeysWithValues: conditionalPolicies.map { ($0.id, $0) }),
                artifact: try engine.compile(schemaText: schemaText, policies: policies),
                builtAt: Date()
            )
            logger.info(
                "Compiled Cedar policy set",
                metadata: [
                    "version": .stringConvertible(version),
                    "conditional_policies": .stringConvertible(conditionalPolicies.count),
                ])
        } catch {
            logger.error(
                "Failed to rebuild the Cedar policy set; keeping the previous one",
                metadata: [
                    "version": .stringConvertible(version),
                    "error": .string("\(error)"),
                ])
        }
    }
}

extension Application {
    private struct CedarPolicySetCacheKey: StorageKey, LockKey {
        typealias Value = CedarPolicySetCache
    }

    /// This replica's compiled Cedar policy set.
    var cedarPolicySet: CedarPolicySetCache {
        get { lazyService(CedarPolicySetCacheKey.self) { CedarPolicySetCache(logger: logger) } }
        set { setService(CedarPolicySetCacheKey.self, to: newValue) }
    }

    /// Hang the compiled-set rebuild off the policy-set version watch. Call
    /// *before* `startPolicySetVersionWatch()`, so the watch's initial refresh
    /// already lands here — that first refresh is what builds the boot-time
    /// set, fresh database included.
    ///
    /// Level-triggered on purpose (`onEveryRefresh`, not `onVersionChange`):
    /// the version cache advances before listeners run, so an edge-triggered
    /// listener whose rebuild failed would never be called again until the
    /// next policy write. Reconciling against the cached set's own version on
    /// every tick keeps the steady state to an integer comparison and turns a
    /// failed rebuild into one interval of staleness instead of an unbounded
    /// one.
    func startCedarPolicySetCache() async {
        await policySetVersion.onEveryRefresh { [self] version in
            await cedarPolicySet.reconcile(version: version, on: db)
        }
    }
}
