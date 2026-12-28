import Fluent
import Foundation

/// The names people know machine principals by.
enum MachinePrincipalNames {
    /// The name of each service account and workload that still exists. A VM or
    /// sandbox goes by its own name, and any other workload by its label or,
    /// without one, its SPIFFE ID.
    static func names(of principals: [IAMPrincipal], on db: any Database) async throws -> [IAMPrincipal: String] {
        var names: [IAMPrincipal: String] = [:]

        let accountIDs = Set(principals.filter { $0.type == .serviceAccount }.map(\.id))
        if !accountIDs.isEmpty {
            for account in try await ServiceAccount.query(on: db).filter(\.$id ~~ accountIDs).all() {
                names[.serviceAccount(try account.requireID())] = account.name
            }
        }

        let workloadIDs = Set(principals.filter { $0.type == .workload }.map(\.id))
        if !workloadIDs.isEmpty {
            let registrations = try await WorkloadRegistration.query(on: db)
                .filter(\.$id ~~ workloadIDs)
                .with(\.$vm)
                .with(\.$sandbox)
                .all()
            for registration in registrations {
                names[.workload(try registration.requireID())] =
                    registration.vm?.name ?? registration.sandbox?.name ?? registration.displayName
                    ?? registration.spiffeID
            }
        }
        return names
    }

    /// What an audit record adds about a machine, because its SPIFFE ID alone
    /// does not say which one it is. A name that can't be read is left out:
    /// losing it must not fail the action being recorded.
    static func auditMetadata(for machine: IAMPrincipal, on db: any Database) async -> [String: String] {
        var metadata = ["actorType": machine.type.rawValue, "actorId": machine.id.uuidString]
        metadata["actorName"] = try? await names(of: [machine], on: db)[machine]
        return metadata
    }
}

/// The names people know any principal by.
enum IAMPrincipalNames {
    /// A person goes by their username, a group by its name, and a machine as
    /// `MachinePrincipalNames` says. One that no longer exists has no name.
    static func names(of principals: [IAMPrincipal], on db: any Database) async throws -> [IAMPrincipal: String] {
        var names = try await MachinePrincipalNames.names(of: principals, on: db)
        let userIDs = Set(principals.filter { $0.type == .user }.map(\.id))
        if !userIDs.isEmpty {
            for user in try await User.query(on: db).filter(\.$id ~~ userIDs).all() {
                names[.user(try user.requireID())] = user.username
            }
        }
        let groupIDs = Set(principals.filter { $0.type == .group }.map(\.id))
        if !groupIDs.isEmpty {
            for group in try await Group.query(on: db).filter(\.$id ~~ groupIDs).all() {
                names[IAMPrincipal(type: .group, id: try group.requireID())] = group.name
            }
        }
        return names
    }
}
