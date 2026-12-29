import Fluent
import Vapor
import Foundation

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class OrganizationalUnit: Model, @unchecked Sendable {
    static let schema = "organizational_units"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var description: String

    // Hierarchical relationships
    @Parent(key: "organization_id")
    var organization: Organization

    @OptionalParent(key: "parent_ou_id")
    var parentOU: OrganizationalUnit?

    // Path for efficient hierarchy queries (e.g., "/org-uuid/ou-uuid/ou-uuid")
    @Field(key: "path")
    var path: String

    // Depth in hierarchy (0 for direct children of org, 1 for their children, etc.)
    @Field(key: "depth")
    var depth: Int

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    // Relationships
    @Children(for: \.$organizationalUnit)
    var projects: [Project]

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String,
        organizationID: UUID,
        parentOUID: UUID? = nil,
        path: String,
        depth: Int,
        labels: [String: String] = [:],
        annotations: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.$organization.id = organizationID
        self.$parentOU.id = parentOUID
        self.path = path
        self.depth = depth
        self.labels = labels
        self.annotations = annotations
    }
}

extension OrganizationalUnit: Content {}

// MARK: - Helper Methods

extension OrganizationalUnit {
    /// The root component every materialized path starts from. Folders and
    /// projects both hang off it, so both derive it here.
    static func organizationPath(_ organizationID: UUID) -> String {
        "/\(organizationID.uuidString)"
    }

    /// The materialized path a folder carries beneath a parent whose own path is
    /// `parentPath` — another folder's `path`, or ``organizationPath(_:)`` for a
    /// top-level folder.
    static func path(under parentPath: String, folderID: UUID) -> String {
        "\(parentPath)/\(folderID.uuidString)"
    }

    /// The deepest `depth` a folder may have: a top-level folder is depth 0,
    /// so this allows 32 levels of folders.
    ///
    /// The bound exists for authorization, not for the UI (STR-373). IAM
    /// assembles a resource's whole ancestor chain before it decides anything
    /// and refuses a chain it could not finish (`IAMResourceTree.maxDepth`).
    /// The longest chain the schema can produce is a DNS record: record → zone
    /// → project → every folder → organization, so the folder levels plus
    /// ``maxNonFolderAncestry`` must fit inside that cap. They do with room to
    /// spare, so a new nested resource type does not need this lowered.
    static let maxDepth = 31

    /// The most chain nodes a resource can add around its folders: the
    /// organization, the project, and the deepest leaf below a project (a DNS
    /// record under its zone).
    static let maxNonFolderAncestry = 4

    /// The folder `folderID` and its ancestors, nearest first, read through the
    /// parent links (the source of truth; `path` is not consulted).
    ///
    /// Stops with ``FolderChainCorruption`` instead of looping when the links
    /// revisit a folder or run past `IAMResourceTree.maxDepth` folders: a row
    /// written before the move endpoint refused cycles (STR-372) must fail a
    /// request clearly, not hang it. A link to a folder with no row ends the
    /// chain, which is what the foreign key makes impossible.
    static func chain(startingAt folderID: UUID, on db: Database) async throws -> [OrganizationalUnit] {
        var chain: [OrganizationalUnit] = []
        var seen: Set<UUID> = []
        var next: UUID? = folderID
        while let id = next {
            guard seen.insert(id).inserted else {
                throw FolderChainCorruption(folderID: folderID, kind: .cycle)
            }
            guard chain.count < IAMResourceTree.maxDepth else {
                throw FolderChainCorruption(folderID: folderID, kind: .runaway)
            }
            guard let folder = try await OrganizationalUnit.find(id, on: db) else { break }
            chain.append(folder)
            next = folder.$parentOU.id
        }
        return chain
    }

    /// Builds the path string for this OU based on its hierarchy.
    ///
    /// Test fixtures use this to give a folder inserted directly its path.
    /// Production create and move derive paths in `FolderTreeService`, which
    /// also enforces the depth bound and the organization lock.
    ///
    /// Throws ``FolderChainCorruption`` when the parent links loop.
    func buildPath(on db: Database) async throws -> String {
        var pathComponents: [String] = [self.$organization.id.uuidString]

        if let parentID = self.$parentOU.id {
            if let selfID = self.id, parentID == selfID {
                throw FolderChainCorruption(folderID: selfID, kind: .cycle)
            }
            let ancestors = try await Self.chain(startingAt: parentID, on: db)
            if let selfID = self.id, ancestors.contains(where: { $0.id == selfID }) {
                throw FolderChainCorruption(folderID: selfID, kind: .cycle)
            }
            pathComponents.append(contentsOf: ancestors.reversed().compactMap { $0.id?.uuidString })
        }

        if let selfId = self.id {
            pathComponents.append(selfId.uuidString)
        }

        return "/" + pathComponents.joined(separator: "/")
    }

    /// Gets all descendant OUs (children, grandchildren, etc.).
    ///
    /// `path` is a true materialized path (`/orgId/ouId/…/selfId`), so a
    /// descendant is exactly a row whose path extends this one. Matching that
    /// prefix is indexable; the `LIKE '%<uuid>%'` contains-match it replaced
    /// could only ever be a sequential scan (issue #692).
    func descendants(on db: Database) async throws -> [OrganizationalUnit] {
        try await OrganizationalUnit.descendants(ofPath: path, on: db)
    }

    /// Descendants of the folder that had `path`. Split out for the move path,
    /// which must find the subtree by the path the folder carried *before* it
    /// moved — the descendants' own paths are only rewritten afterwards.
    ///
    /// Sorted by name so a caller assembling a tree from one flat load orders
    /// each sibling group the way the per-level queries it replaced did.
    static func descendants(ofPath path: String, on db: Database) async throws -> [OrganizationalUnit] {
        try await OrganizationalUnit.query(on: db)
            .filter(\.$path, .contains(inverse: false, .prefix), "\(path)/")
            .sort(\.$name)
            .all()
    }

    /// The IDs of this OU and every ancestor OU up to (but excluding) the root
    /// organization, derived from the materialized `path`. The `path` is
    /// `/orgId/ouId/…/selfId`, so its first component is the organization and
    /// every remaining component is an OU from the root ancestor down to self.
    /// Falls back to just this OU's own id when the path can't be parsed.
    func ancestorAndSelfOUIDs() -> [UUID] {
        let ids = path.split(separator: "/").dropFirst().compactMap { UUID(uuidString: String($0)) }
        if ids.isEmpty, let selfId = self.id {
            return [selfId]
        }
        return ids
    }
}

/// A folder's parent links never reach the organization: they loop, or run
/// longer than any authorization walk would follow.
///
/// The API refuses to write either shape (STR-372, STR-373); this is what a row
/// written before that, or by hand, produces instead of an endless walk. It is
/// a `409`, not a `500`: the request was well formed, the stored tree is what
/// stands in the way, and `GET /api/hierarchy/validate` names the folders to
/// move.
struct FolderChainCorruption: AbortError, Equatable {
    enum Kind: Equatable {
        case cycle
        case runaway
        /// The chain links to this folder id, which has no row.
        case missingAncestor(UUID)
    }

    let folderID: UUID
    let kind: Kind

    var status: HTTPResponseStatus { .conflict }

    var reason: String {
        switch kind {
        case .cycle:
            return "Folder \(folderID) has a parent chain that loops back on itself. "
                + "Run GET /api/hierarchy/validate, then move one folder in the cycle under an explicit parent "
                + "with the operator command `App reparent-folder`."
        case .runaway:
            return "Folder \(folderID) has a parent chain longer than \(IAMResourceTree.maxDepth) folders. "
                + "Run GET /api/hierarchy/validate, then move the subtree higher with `App reparent-folder`."
        case .missingAncestor(let missingID):
            return "Folder \(folderID) has a parent chain that links to folder \(missingID), which does not exist. "
                + "Run GET /api/hierarchy/validate, then move the folder below the break under an existing parent "
                + "with `App reparent-folder`."
        }
    }
}

// MARK: - DTOs

struct CreateOrganizationalUnitRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String
    var parentOuId: UUID?
    var labels: [String: String]?
    var annotations: [String: String]?

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct UpdateOrganizationalUnitRequest: Content, ValidatedRequestBody {
    var name: String?
    let description: String?
    var labels: [String: String]?
    var annotations: [String: String]?

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct OrganizationalUnitResponse: Content {
    let id: UUID?
    let name: String
    let description: String
    let organizationId: UUID
    let parentOuId: UUID?
    let path: String
    let depth: Int
    let labels: [String: String]
    let annotations: [String: String]
    let createdAt: Date?
    let childOuCount: Int?
    let projectCount: Int?

    init(from ou: OrganizationalUnit, childOuCount: Int? = nil, projectCount: Int? = nil) {
        self.id = ou.id
        self.name = ou.name
        self.description = ou.description
        self.organizationId = ou.$organization.id
        self.parentOuId = ou.$parentOU.id
        self.path = ou.path
        self.depth = ou.depth
        self.labels = ou.labels
        self.annotations = ou.annotations
        self.createdAt = ou.createdAt
        self.childOuCount = childOuCount
        self.projectCount = projectCount
    }
}
