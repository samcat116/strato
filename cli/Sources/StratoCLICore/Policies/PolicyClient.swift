import Foundation
import StratoAPIClient

/// Turns the names in a policy command into the IDs that the API takes. The
/// server does the looking up, so that it finds only what the caller may read.
public struct PolicyClient: Sendable {
    public let client: any APIProtocol
    /// From `--org` or the context. Nil until a name needs it.
    private let organization: String?

    public init(client: any APIProtocol, organization: String?) {
        self.client = client
        self.organization = organization
    }

    /// The organization given, or the only one the caller is in.
    public func organizationID() async throws -> String {
        if let organization { return organization }
        let organizations = try await client.listOrganizations().ok.body.json
        guard organizations.count == 1, let only = organizations.first?.id else {
            throw CLIError.config(
                "Pass --org <id>, or set an organization on the context with 'strato context set'. "
                    + "'strato org list' shows yours.")
        }
        return only
    }

    public struct Names: Sendable {
        public var who: [Components.Schemas.AccessPolicyWho]
        public var except: [Components.Schemas.AccessPolicyWho]
        public var places: [Components.Schemas.AccessPolicyPlace]
    }

    public func names(who: [String], except: [String], places: [String]) async throws -> Names {
        guard !(who + except + places).isEmpty else { return Names(who: [], except: [], places: []) }
        let found = try await client.lookUpAccessPolicyNames(
            body: .json(.init(organizationId: organizationID(), who: who + except, _where: places))
        ).ok.body.json
        let principals = try found.who.map { match in
            guard let type = Components.Schemas.AccessPolicyWhoType(rawValue: match._type) else {
                throw unknown(match._type)
            }
            // A label goes by its key and value.
            return Components.Schemas.AccessPolicyWho(
                _type: type, id: type == .label ? nil : match.id, key: match.key, value: match.value)
        }
        return Names(
            who: Array(principals.prefix(who.count)), except: Array(principals.dropFirst(who.count)),
            places: try found._where.map { match in
                guard let type = Components.Schemas.IAMNodeType(rawValue: match._type) else {
                    throw unknown(match._type)
                }
                return .init(_type: type, id: match.id)
            })
    }

    /// Who is meant, when only a machine will do.
    public func machines(
        _ references: [String]
    ) async throws -> [(type: Components.Schemas.GroupMachineType, id: String)] {
        try await zip(references, names(who: references, except: [], places: []).who).map { reference, found in
            guard let type = Components.Schemas.GroupMachineType(rawValue: found._type.rawValue), let id = found.id
            else {
                throw CLIError.config(
                    "'\(reference)' is not a machine. Name a VM, a sandbox or a service account, such as vm/web-1.")
            }
            return (type, id)
        }
    }

    private func unknown(_ type: String) -> CLIError {
        .unexpectedResponse("The server named the type '\(type)', which this version doesn't know.")
    }

    /// A policy by name or ID.
    public func policy(_ reference: String) async throws -> Components.Schemas.AccessPolicy {
        if UUID(uuidString: reference) != nil {
            return try await client.getAccessPolicy(path: .init(policyID: reference)).ok.body.json
        }
        let found = try await client.listAccessPolicies(
            query: .init(organization: organizationID(), name: reference)
        ).ok.body.json.items
        guard let policy = found.first else {
            throw CLIError.config("You can see no policy named '\(reference)' in this organization.")
        }
        return policy
    }

    // MARK: - Files

    public func plan(
        _ request: Components.Schemas.AccessPolicyPlanRequest
    ) async throws -> Components.Schemas.AccessPolicyPlan {
        try await client.planAccessPolicies(body: .json(request)).ok.body.json
    }

    public enum Outcome: Sendable {
        case applied(Components.Schemas.AccessPolicyPlan)
        /// Something changed in between. Nothing was applied, and this is what
        /// applying would do now.
        case outdated(Components.Schemas.AccessPolicyPlan)
    }

    public static let outdated = CLIError.config(
        "The policies or the files changed since the plan was made. Nothing was applied. This is the plan now.")

    /// Carries out a plan that somebody agreed to.
    public func apply(
        _ plan: Components.Schemas.AccessPolicyPlan, of request: Components.Schemas.AccessPolicyPlanRequest
    ) async throws -> Outcome {
        do {
            return .applied(
                try await client.applyAccessPolicies(
                    body: .json(
                        .init(
                            organizationId: request.organizationId, set: request.set, policies: request.policies,
                            fingerprint: plan.fingerprint))
                ).ok.body.json)
        } catch {
            guard case .api(status: 409, _) = CLIError.from(error) else { throw error }
            // Other reasons for a 409, such as the last administrator, stay as
            // they are and refuse the new plan too.
            let now = try await self.plan(request)
            guard now.fingerprint != plan.fingerprint else { throw error }
            return .outdated(now)
        }
    }
}
