import Fluent
import Vapor

/// What there is to permit, and the version of the compiled policies.
struct IAMCatalogController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let iam = routes.grouped("api", "iam")
        iam.get("actions", use: actions)
        iam.get("policy-set", "version", use: policySetVersion)
    }

    // MARK: - DTOs

    /// One action, with what an editor needs to place it (issue #605).
    struct ActionCatalogEntry: Content, Equatable, Sendable {
        let action: String
        let service: String
        /// The tree-node types this action can be requested against, in wire
        /// naming (`virtual_machine`, `organizational_unit`, …). Container
        /// types appear because `create`/`list` checks target the container.
        let resourceTypes: [String]
        /// The built-in roles that include it. Empty for an action that a policy
        /// has to name itself.
        let roles: [String]
        /// Granted by bare organization membership, with no policy behind it
        /// (`IAMRoleRegistry.membershipDerivedActions`).
        let membershipDerived: Bool
    }

    /// The actions of one service, the grouping the editor renders.
    struct ActionServiceGroup: Content, Equatable, Sendable {
        let service: String
        let actions: [ActionCatalogEntry]
    }

    struct ActionCatalogResponse: Content, Equatable, Sendable {
        let services: [ActionServiceGroup]
    }

    struct PolicySetVersionResponse: Content {
        /// The version in the database — what a write would build on.
        let version: Int
        /// The version *this replica* has observed. A lag between the two is
        /// normal for a moment after a change and self-corrects; a persistent
        /// one means this replica is missing invalidations.
        let replicaVersion: Int
        let latest: PolicySetVersion?
    }

    // MARK: - Routes

    /// GET /api/iam/actions
    ///
    /// The action vocabulary, generated from the registry. Authenticated only:
    /// it describes the software, not any deployment's policies.
    func actions(req: Request) async throws -> ActionCatalogResponse {
        req.markUndecidedRead()
        // Without the platform's actions, which no policy can give one by one.
        let entries = IAMRoleRegistry.allActions.subtracting(IAMRoleRegistry.platformActions).sorted()
            .map(Self.entry(for:))
        let grouped = Dictionary(grouping: entries, by: \.service)
        return ActionCatalogResponse(
            services: grouped.keys.sorted().map { service in
                ActionServiceGroup(service: service, actions: grouped[service] ?? [])
            })
    }

    /// GET /api/iam/policy-set/version
    ///
    /// The version stamped into decision logs and used to invalidate each
    /// replica's compiled policy set. System-admin only: it describes the
    /// deployment, not any one organization's policies.
    func policySetVersion(req: Request) async throws -> PolicySetVersionResponse {
        try await req.requirePlatformAction(
            "platform:readDecisions", "Reading the policy-set version requires system admin")
        let latest = try await PolicySetVersion.query(on: req.db)
            .sort(\.$version, .descending)
            .first()
        return PolicySetVersionResponse(
            version: latest?.version ?? 0,
            replicaVersion: await req.application.policySetVersion.currentVersion,
            latest: latest
        )
    }

    /// The same everywhere: it comes from `IAMRoleRegistry` and
    /// `CedarSchemaBuilder`, like the Cedar schema, so the editor can't offer an
    /// action that a write would refuse.
    private static func entry(for action: String) -> ActionCatalogEntry {
        let service = action.split(separator: ":", maxSplits: 1).first.map(String.init) ?? action
        let cedarTypes = Set(CedarSchemaBuilder.resourceTypes(for: action).map(\.rawValue))
        return ActionCatalogEntry(
            action: action,
            service: service,
            resourceTypes: IAMNodeType.allCases
                .filter { $0 != .platform && cedarTypes.contains($0.cedarEntityType.rawValue) }
                .map(\.rawValue)
                .sorted(),
            roles: IAMRoleRegistry.roles(granting: action).map(\.rawValue).sorted(),
            membershipDerived: IAMRoleRegistry.membershipDerivedActions.contains(action)
        )
    }
}
