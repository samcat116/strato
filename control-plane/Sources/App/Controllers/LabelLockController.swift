import Fluent
import Vapor

/// Locks on label keys, so that only whoever manages labels at an organization
/// or folder changes them below (issue #1842):
///
/// - `GET /api/organizations/:organizationID/label-locks`
/// - `POST /api/organizations/:organizationID/label-locks`
/// - `DELETE /api/organizations/:organizationID/label-locks/:lockID`
///
/// Locking and unlocking take `label:manage` at the place. Whoever has that may
/// change every label below it already, so a lock takes nothing from them, and
/// removing one gives them nothing.
struct LabelLockController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let locks = routes.grouped("api", "organizations", ":organizationID", "label-locks")
        locks.get(use: list)
        locks.post(use: create)
        locks.delete(":lockID", use: delete)
    }

    /// The locks of the whole organization, and of the folders the caller can read.
    func list(req: Request) async throws -> LabelLockListResponse {
        let organization = try Self.organization(req)
        try await req.authorize("org:read", on: organization)
        let locks = try await LabelKeyLock.query(on: req.db)
            .filter(\.$organizationID == organization.id).sort(\.$key).sort(\.$createdAt).all()
        let folders = Set(locks.compactMap(\.folderID)).map { IAMNode(type: .organizationalUnit, id: $0) }
        let readable = try await req.canFilter("folder:read", on: folders).union([organization])
        return LabelLockListResponse(
            items: try await LabelLockResponse.make(locks.filter { readable.contains($0.place) }, for: req))
    }

    func create(req: Request) async throws -> Response {
        let organization = try Self.organization(req)
        let body = try req.content.decodeValidated(CreateLabelLockRequest.self)
        var place = organization
        if let folderID = body.folderId {
            place = IAMNode(type: .organizationalUnit, id: folderID)
            let chain = try await IAMResourceTree.resolve(place, cache: req.iamCache, on: req.db).chain
            guard chain.contains(organization) else { throw Abort(.notFound, reason: "Folder not found") }
        }
        try await req.requireLabelLocking(at: place)

        let added = try await LabelKeyLocks.lock([body.key], at: place, createdBy: req.actingUserID, on: req.db)
        guard !added.isEmpty else {
            throw Abort(.conflict, reason: "The label '\(body.key)' is locked there already")
        }
        let locks = try await LabelKeyLocks.along([place], keys: [body.key], on: req.db)
        guard let lock = try await LabelLockResponse.make(locks, for: req).first else {
            throw Abort(.conflict, reason: "The lock was removed again")
        }
        return try await lock.encodeResponse(status: .created, for: req)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let organization = try Self.organization(req)
        let lockID = try req.requireUUIDParameter("lockID", reason: "Invalid lock ID")
        let lock = try await LabelKeyLock.query(on: req.db)
            .filter(\.$id == lockID).filter(\.$organizationID == organization.id).first()
        guard let lock else {
            try await req.authorize("org:read", on: organization)
            throw Abort(.notFound, reason: "Lock not found")
        }
        try await req.requireLabelLocking(at: lock.place)
        try await lock.delete(on: req.db)
        return .noContent
    }

    private static func organization(_ req: Request) throws -> IAMNode {
        IAMNode(
            type: .organization,
            id: try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID"))
    }
}

extension Request {
    /// What it takes to lock a label key at `place`, or to unlock it.
    func requireLabelLocking(at place: IAMNode) async throws {
        try await authorize(
            IAMRoleRegistry.labelAction, on: place,
            "Locking and unlocking labels takes '\(IAMRoleRegistry.labelAction)' at that place.")
    }
}

struct CreateLabelLockRequest: Content, ValidatedRequestBody {
    var key: String
    /// The folder to lock it in, or nil for the whole organization.
    var folderId: UUID?

    mutating func validate() throws {
        try Validate.labels([key: ""], "key")
    }
}

struct LabelLockListResponse: Content {
    let items: [LabelLockResponse]
}

struct LabelLockResponse: Content {
    let id: UUID
    let key: String
    let place: Place
    /// Whether the caller may change such a label below that place, and unlock it.
    let canManage: Bool
    let createdAt: Date?

    /// Where it is locked.
    struct Place: Content, CustomStringConvertible {
        /// `organization` or `organizational_unit`.
        let type: String
        let id: UUID
        let name: String

        var description: String {
            type == IAMNodeType.organization.rawValue ? "the organization '\(name)'" : "the folder '\(name)'"
        }

        /// The places of these locks, by node.
        static func describe(_ locks: [LabelKeyLock], on db: any Database) async throws -> [IAMNode: Place] {
            var places: [IAMNode: Place] = [:]
            func add(_ node: IAMNode, _ name: String) {
                places[node] = Place(type: node.type.rawValue, id: node.id, name: name)
            }
            let organizations = Set(locks.filter { $0.folderID == nil }.map(\.organizationID))
            if !organizations.isEmpty {
                for row in try await Organization.query(on: db).filter(\.$id ~~ organizations).all() {
                    add(IAMNode(type: .organization, id: try row.requireID()), row.name)
                }
            }
            let folders = Set(locks.compactMap(\.folderID))
            if !folders.isEmpty {
                for row in try await OrganizationalUnit.query(on: db).filter(\.$id ~~ folders).all() {
                    add(IAMNode(type: .organizationalUnit, id: try row.requireID()), row.name)
                }
            }
            return places
        }
    }

    static func make(_ locks: [LabelKeyLock], for req: Request) async throws -> [LabelLockResponse] {
        let places = try await Place.describe(locks, on: req.db)
        // Only says whether to offer unlocking.
        let managed = try await PolicyUsage.asking {
            try await req.canFilter(IAMRoleRegistry.labelAction, on: Array(places.keys))
        }
        return try locks.compactMap { lock in
            // Its place was deleted a moment ago, and the lock with it.
            guard let place = places[lock.place] else { return nil }
            return LabelLockResponse(
                id: try lock.requireID(), key: lock.key, place: place, canManage: managed.contains(lock.place),
                createdAt: lock.createdAt)
        }
    }
}
