import Fluent
import Vapor

/// Read API for the history of labels (issue #1839), open to whoever may read
/// the audit trail of the same place:
///
/// - `GET /api/label-changes`: `platform:readAuditEvents`; every organization.
/// - `GET /api/organizations/:organizationID/label-changes`: organization
///   admins; changes of resources that were in that organization at the time.
struct LabelChangeController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.grouped("api", "label-changes").get(use: listAll)
        routes.grouped("api", "organizations", ":organizationID", "label-changes")
            .get(use: listForOrganization)
    }

    struct ListQuery: Content {
        var organizationID: UUID?
        var resourceType: String?
        var resourceID: UUID?
        var key: String?
        var from: String?
        var to: String?
    }

    func listAll(req: Request) async throws -> PagedResponse<LabelChangeResponse> {
        try await req.requirePlatformAction("platform:readAuditEvents")
        let query = try req.query.decode(ListQuery.self)
        return try await list(query, organizationID: query.organizationID, on: req)
    }

    func listForOrganization(req: Request) async throws -> PagedResponse<LabelChangeResponse> {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        try await OrganizationAccessService.requireAdmin(organizationID: organizationID, on: req)
        return try await list(req.query.decode(ListQuery.self), organizationID: organizationID, on: req)
    }

    private func list(
        _ query: ListQuery, organizationID: UUID?, on req: Request
    ) async throws -> PagedResponse<LabelChangeResponse> {
        let paging = try ListPaging.decode(from: req)

        let matching = LabelChange.query(on: req.db)
        if let organizationID { matching.filter(\.$organizationID == organizationID) }
        if let type = query.resourceType {
            guard type == AddLabelsToGroups.historyType || IAMNodeType(rawValue: type) != nil else {
                throw Abort(.badRequest, reason: "Unknown resourceType '\(type)'")
            }
            matching.filter(\.$resourceType == type)
        }
        if let resourceID = query.resourceID { matching.filter(\.$resourceID == resourceID) }
        if let key = query.key { matching.filter(\.$key == key) }
        if let from = query.from { matching.filter(\.$createdAt >= (try Self.timestamp(from, "from"))) }
        if let to = query.to {
            // Responses show times in whole seconds, so one of those means all
            // of its second. Passing a change's own time includes the change.
            let instant = try Self.timestamp(to, "to")
            if instant.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) == 0 {
                matching.filter(\.$createdAt < instant.addingTimeInterval(1))
            } else {
                matching.filter(\.$createdAt <= instant)
            }
        }

        let total = try await matching.copy().count()
        let changes =
            try await matching
            .sort(\.$createdAt, .descending).sort(\.$id, .descending)
            .offset(paging.offset).limit(paging.limit)
            .all()
        let names = try await Self.actorNames(of: changes, on: req.db)
        return PagedResponse(
            items: try changes.map { change in
                try LabelChangeResponse(from: change, actorName: change.actorID.flatMap { names[$0] })
            },
            total: total, limit: paging.limit, offset: paging.offset)
    }

    private static func timestamp(_ value: String, _ parameter: String) throws -> Date {
        guard let date = AuditEventController.timestamp(value) else {
            throw Abort(.badRequest, reason: "'\(parameter)' must be an ISO 8601 time or Unix seconds")
        }
        return date
    }

    /// The names of the callers that still exist. A deleted one keeps its id.
    private static func actorNames(of changes: [LabelChange], on db: any Database) async throws -> [UUID: String] {
        var names: [UUID: String] = [:]
        let userIDs = Set(changes.filter { $0.actorType == .user }.compactMap(\.actorID))
        if !userIDs.isEmpty {
            for user in try await User.query(on: db).filter(\.$id ~~ userIDs).all() {
                names[try user.requireID()] = user.username
            }
        }
        let machines = Set(changes.compactMap { MutationActor(type: $0.actorType, id: $0.actorID).machine })
        for (machine, name) in try await MachinePrincipalNames.names(of: Array(machines), on: db) {
            names[machine.id] = name
        }
        return names
    }
}

struct LabelChangeResponse: Content {
    let id: UUID
    let resourceType: String
    let resourceID: UUID
    let resourceName: String?
    let organizationID: UUID?
    let projectID: UUID?
    let key: String
    let oldValue: String?
    let newValue: String?
    let actorType: MutationActorType
    let actorID: UUID?
    let actorName: String?
    let createdAt: Date

    init(from change: LabelChange, actorName: String?) throws {
        self.id = try change.requireID()
        self.resourceType = change.resourceType
        self.resourceID = change.resourceID
        self.resourceName = change.resourceName
        self.organizationID = change.organizationID
        self.projectID = change.projectID
        self.key = change.key
        self.oldValue = change.oldValue
        self.newValue = change.newValue
        self.actorType = change.actorType
        self.actorID = change.actorID
        self.actorName = actorName
        self.createdAt = change.createdAt
    }
}
