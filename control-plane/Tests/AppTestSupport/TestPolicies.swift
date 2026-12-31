import Fluent
import Foundation

@testable import App

/// Saves a policy as the API does, without the checks of who may.
///
/// - Parameter who: whom it is for. Nil in a block means everyone.
@discardableResult
package func savePolicy(
    _ name: String? = nil, _ effect: AccessPolicyEffect, _ permissions: [String], who: Set<IAMPrincipal>?,
    except: Set<IAMPrincipal> = [], at places: Set<IAMNode>, when condition: String? = nil, endsAt: Date? = nil,
    on db: any Database
) async throws -> AccessPolicy {
    var organizationID: UUID?
    for place in places where organizationID == nil {
        organizationID = try await CrossOrgBindingGate.rootOrganizationID(of: place, on: db)
    }
    let policy = AccessPolicy(
        organizationID: organizationID, name: name ?? "test-\(UUID())", effect: effect, permissions: permissions,
        everyone: who == nil,
        condition: condition, endsAt: endsAt)
    try await policy.create(on: db)
    try await AccessPolicyStore.insertNames(
        of: policy, .init(who: who ?? [], except: except, places: places), on: db)
    if condition != nil { try await PolicySetVersionService.bump(reason: "test", on: db) }
    return policy
}

/// A policy that blocks these permissions at a place and beneath it, for everyone.
@discardableResult
package func saveBlock(
    _ permissions: [String], at place: IAMNode, who: Set<IAMPrincipal>? = nil, when condition: String? = nil,
    on db: any Database
) async throws -> AccessPolicy {
    try await savePolicy(nil, .block, permissions, who: who, at: [place], when: condition, on: db)
}

/// A policy that gives somebody these permissions at a place and beneath it.
@discardableResult
package func saveAllow(
    _ permissions: [String], to principal: IAMPrincipal, at place: IAMNode, on db: any Database
) async throws -> AccessPolicy {
    try await savePolicy(nil, .allow, permissions, who: [principal], at: [place], on: db)
}

/// What a request says about the policies that apply to it (`CedarPolicyMatches`).
package func policiesContext(
    allow: [CedarEntityUID] = [], block: [CedarEntityUID] = [], blockEveryone: Bool = false
) -> CedarValue {
    func names(_ principals: [CedarEntityUID]) -> CedarValue {
        func set(_ type: CedarEntityType) -> CedarValue {
            .set(principals.filter { $0.type == type.rawValue }.map { .entity($0) })
        }
        return .record([
            "users": set(.user), "groups": set(.group), "serviceAccounts": set(.serviceAccount),
            "workloads": set(.workload),
        ])
    }
    return .record([
        "allow": names(allow), "block": names(block), "blockEveryone": .bool(blockEveryone), "conditional": .set([]),
    ])
}

extension CedarEntityUID {
    /// The UID as it appears in policy text.
    package var cedarLiteral: String { "\(type)::\(CedarText.stringLiteral(id))" }
}
