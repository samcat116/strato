import Fluent
import Foundation

/// Which labels the policies of a place read (issue #1842).
enum LabelRules {
    /// The label keys read by the rules that can apply to something at the end of
    /// `chain`. A text that no longer parses reads none: it isn't in force either.
    ///
    /// Policies with a condition or labels count for their whole organization, because
    /// what is asked is which keys mean something there, not what one policy covers.
    static func keys(along chain: [IAMNode], on db: any Database) async throws -> Set<String> {
        var keys: Set<String> = []
        if let organization = chain.last, organization.type == .organization {
            for policy in try await AccessPolicy.query(on: db)
                .filter(\.$organizationID == organization.id)
                .group(.or, { $0.filter(\.$condition != nil).filter(\.$labels != nil) }).all()
            {
                guard policy.endsAt.map({ $0 > Date() }) ?? true else { continue }
                keys.formUnion(policy.labels?.keys ?? [])
                guard let condition = policy.condition else { continue }
                keys.formUnion((try? CedarConditionInspector.labelKeys(in: condition)) ?? [])
            }
        }
        return keys
    }
}
