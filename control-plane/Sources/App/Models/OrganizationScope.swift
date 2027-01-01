import Fluent
import Vapor

/// The org-or-OU owner shared by organization-scoped infrastructure resources
/// (agents, sites, registration tokens; logical networks join in a later
/// phase). Mirrors Project's parent model: exactly one of organization /
/// organizational unit, stored as two nullable FK columns with the one-of
/// invariant enforced in application code.
enum OrganizationScope: Hashable, Sendable {
    case organization(UUID)
    case organizationalUnit(UUID)

    /// The typed IAM node naming this scope's immediate owner. Checks on
    /// OU-scoped infrastructure inherit access up the OU chain.
    var checkNode: IAMNode {
        switch self {
        case .organization(let id):
            return IAMNode(type: .organization, id: id)
        case .organizationalUnit(let id):
            return IAMNode(type: .organizationalUnit, id: id)
        }
    }

    var organizationID: UUID? {
        if case .organization(let id) = self { return id }
        return nil
    }

    var organizationalUnitID: UUID? {
        if case .organizationalUnit(let id) = self { return id }
        return nil
    }

    /// The root organization: the org itself, or the OU's owning organization.
    /// Nil only for a dangling OU reference.
    func rootOrganizationID(on db: Database) async throws -> UUID? {
        switch self {
        case .organization(let id):
            return id
        case .organizationalUnit(let id):
            return try await OrganizationalUnit.find(id, on: db)?.$organization.id
        }
    }

    /// Builds a scope from a request's optional org/OU fields, enforcing the
    /// one-of invariant. `required: false` allows both-nil (returns nil);
    /// both-set is always an error.
    static func from(
        organizationID: UUID?,
        organizationalUnitID: UUID?,
        required: Bool = true
    ) throws -> OrganizationScope? {
        switch (organizationID, organizationalUnitID) {
        case (.some, .some):
            throw Abort(
                .badRequest,
                reason: "Provide either organizationId or organizationalUnitId, not both")
        case (.some(let org), .none):
            return .organization(org)
        case (.none, .some(let ou)):
            return .organizationalUnit(ou)
        case (.none, .none):
            guard !required else {
                throw Abort(.badRequest, reason: "Either organizationId or organizationalUnitId is required")
            }
            return nil
        }
    }

    /// Whether this scope contains `other`: an organization contains every
    /// scope rooted in it; an OU contains itself and its descendant OUs (an
    /// OU never contains org-level scopes — capacity delegated to an OU must
    /// not absorb org-wide resources without an explicit rescope).
    func contains(_ other: OrganizationScope, on db: Database) async throws -> Bool {
        switch self {
        case .organization(let orgID):
            return try await other.rootOrganizationID(on: db) == orgID
        case .organizationalUnit(let ouID):
            guard case .organizationalUnit(let otherOUID) = other else { return false }
            // Walk the other OU's ancestry; bounded by OU nesting depth.
            var current: UUID? = otherOUID
            while let currentID = current {
                if currentID == ouID { return true }
                current = try await OrganizationalUnit.find(currentID, on: db)?.$parentOU.id
            }
            return false
        }
    }

    /// Resolves and validates the referenced parent, failing the request with
    /// a client error when it doesn't exist (a typo'd id must not silently
    /// mint an unowned resource).
    func validateExists(on db: Database) async throws {
        switch self {
        case .organization(let id):
            guard try await Organization.find(id, on: db) != nil else {
                throw Abort(.badRequest, reason: "Organization \(id) does not exist")
            }
        case .organizationalUnit(let id):
            guard try await OrganizationalUnit.find(id, on: db) != nil else {
                throw Abort(.badRequest, reason: "Folder \(id) does not exist")
            }
        }
    }
}

extension OrganizationScope {
    /// Every scope that contains the project: the folders above it, and its
    /// organization. Empty when the project is gone or belongs to neither.
    static func containing(projectID: UUID, on db: any Database) async throws -> Set<OrganizationScope> {
        guard let project = try await Project.find(projectID, on: db) else { return [] }
        if let organizationID = project.$organization.id { return [.organization(organizationID)] }
        var scopes: Set<OrganizationScope> = []
        var folderID = project.$organizationalUnit.id
        while let id = folderID, scopes.insert(.organizationalUnit(id)).inserted {
            guard let folder = try await OrganizationalUnit.find(id, on: db) else { break }
            scopes.insert(.organization(folder.$organization.id))
            folderID = folder.$parentOU.id
        }
        return scopes
    }
}

extension Sequence<Agent> {
    /// The hosts that may run this project's workloads and hold its data: those
    /// enrolled for its organization or for a folder above it.
    ///
    /// Every choice of a host has to start from this. A host sees the
    /// environment variables, pull credentials and disks of what is placed on
    /// it, and an organization's admins can enroll hosts of their own (#1943).
    /// A host without an owner serves nobody.
    func serving(projectID: UUID, on db: any Database) async throws -> [Agent] {
        let scopes = try await OrganizationScope.containing(projectID: projectID, on: db)
        return filter { $0.organizationScope.map(scopes.contains) ?? false }
    }
}

extension QueryBuilder<Agent> {
    /// Only the hosts of these owners. With `OrganizationScope.containing` it
    /// asks the same as `serving(projectID:on:)`, before any row is loaded.
    func owned(by scopes: Set<OrganizationScope>) -> Self {
        group(.or) { owner in
            owner.filter(\.$organization.$id ~~ scopes.compactMap(\.organizationID))
            owner.filter(\.$organizationalUnit.$id ~~ scopes.compactMap(\.organizationalUnitID))
        }
    }
}
