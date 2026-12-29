import Fluent
import Foundation

/// Which labels the policies and guardrails of a place read (issue #1842).
enum LabelRules {
    /// The label keys read by the rules that can apply to something at the end of
    /// `chain`. A text that no longer parses reads none: it isn't in force either.
    ///
    /// Policies with a condition or labels count for their whole organization, because
    /// what is asked is which keys mean something there, not what one policy covers.
    static func keys(along chain: [IAMNode], on db: any Database) async throws -> Set<String> {
        var keys: Set<String> = []
        for guardrail in try await GuardrailStore.effective(along: chain, on: db) where guardrail.authored {
            keys.formUnion(labelKeys(of: guardrail))
        }
        let owners = chain.filter { $0.type == .organization || $0.type == .project }.map(\.id)
        if !owners.isEmpty {
            for policy in try await IAMPolicy.query(on: db)
                .filter(\.$ownerID ~~ owners).filter(\.$enabled == true).all()
            {
                keys.formUnion((try? CedarAuthoredPolicyInspector.labelKeys(cedarText: policy.cedarText)) ?? [])
            }
        }
        if let organization = chain.last, organization.type == .organization {
            for policy in try await AccessPolicy.query(on: db)
                .filter(\.$organizationID == organization.id)
                .group(.or, { $0.filter(\.$condition != nil).filter(\.$labels != nil) }).all()
            {
                guard policy.endsAt.map({ $0 > Date() }) ?? true else { continue }
                keys.formUnion(policy.labels?.keys ?? [])
                guard let condition = policy.condition else { continue }
                keys.formUnion((try? CedarAuthoredPolicyInspector.labelKeys(condition: condition)) ?? [])
            }
        }
        return keys
    }

    static func labelKeys(of guardrail: Guardrail) -> Set<String> {
        guard guardrail.authored, let text = guardrail.cedarText else { return [] }
        return (try? CedarAuthoredPolicyInspector.labelKeys(cedarText: text)) ?? []
    }
}
