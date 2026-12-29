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
        public var who: [Components.Schemas.AccessPolicyName]
        public var except: [Components.Schemas.AccessPolicyName]
        public var places: [Components.Schemas.IAMNode]
    }

    public func names(who: [String], except: [String], places: [String]) async throws -> Names {
        guard !(who + except + places).isEmpty else { return Names(who: [], except: [], places: []) }
        let found = try await client.lookUpAccessPolicyNames(
            body: .json(.init(organizationId: organizationID(), who: who + except, _where: places))
        ).ok.body.json
        let principals = try found.who.map { match in
            guard let type = Components.Schemas.AccessPolicyNameType(rawValue: match._type) else {
                throw unknown(match._type)
            }
            return Components.Schemas.AccessPolicyName(_type: type, id: match.id)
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
}
