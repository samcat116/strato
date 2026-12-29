import Fluent
import SQLKit
import Vapor

/// The labels a place uses, for suggesting them where one is typed, so that
/// `team` doesn't also become `Team` (issue #1841):
///
/// - `GET /api/organizations/:organizationID/label-keys`
/// - `GET /api/projects/:projectID/label-keys`
///
/// Both take `label:manage` there. Values can say things about resources the
/// caller can't read, and only somebody who may set labels has a use for them.
/// Somebody who may set them in the whole organization is told all of its labels
/// for a project too: a new project should start with the words others use.
struct LabelKeyController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.grouped("api", "organizations", ":organizationID", "label-keys").get(use: listForOrganization)
        routes.grouped("api", "projects", ":projectID", "label-keys").get(use: listForProject)
    }

    /// The most key and value pairs that are returned, the most used first.
    static let maxPairs = 1000

    func listForOrganization(req: Request) async throws -> LabelKeyListResponse {
        let id = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        try await req.authorize(IAMRoleRegistry.labelAction, on: IAMNode(type: .organization, id: id))
        return try await Self.keys(organizationID: id, projectID: nil, on: req.db)
    }

    func listForProject(req: Request) async throws -> LabelKeyListResponse {
        let id = try req.requireUUIDParameter("projectID", reason: "Invalid project ID")
        try await req.authorize(IAMRoleRegistry.labelAction, on: IAMNode(type: .project, id: id))
        guard let project = try await Project.find(id, on: req.db) else {
            throw Abort(.notFound, reason: "Project not found")
        }
        guard let organizationID = try await project.getRootOrganizationId(on: req.db) else {
            throw Abort(.notFound, reason: "Project has no organization")
        }
        let managesOrganization = try await req.can(
            IAMRoleRegistry.labelAction, on: IAMNode(type: .organization, id: organizationID))
        return try await Self.keys(
            organizationID: organizationID, projectID: managesOrganization ? nil : id, on: req.db)
    }

    /// Read from the history of labels, which has every type in one table: the
    /// last value each resource had. That includes resources deleted since.
    private static func keys(
        organizationID: UUID, projectID: UUID?, on db: any Database
    ) async throws -> LabelKeyListResponse {
        struct Row: Decodable {
            let key: String
            let value: String
        }
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        var place: SQLQueryString = "organization_id = \(bind: organizationID)"
        if let projectID { place = "\(place) AND project_id = \(bind: projectID)" }
        let rows = try await sql.raw(
            """
            SELECT key, new_value AS value FROM (
                SELECT DISTINCT ON (resource_type, resource_id, key) key, new_value FROM label_changes
                WHERE \(place) ORDER BY resource_type, resource_id, key, created_at DESC
            ) latest
            WHERE new_value IS NOT NULL
            GROUP BY key, new_value ORDER BY count(*) DESC, key, new_value LIMIT \(bind: maxPairs)
            """
        ).all(decoding: Row.self)

        var items: [LabelKeyResponse] = []
        for row in rows {
            if let index = items.firstIndex(where: { $0.key == row.key }) {
                items[index].values.append(row.value)
            } else {
                items.append(LabelKeyResponse(key: row.key, values: [row.value]))
            }
        }
        return LabelKeyListResponse(items: items)
    }
}

struct LabelKeyListResponse: Content {
    /// The most used key first.
    let items: [LabelKeyResponse]
}

struct LabelKeyResponse: Content {
    let key: String
    /// The most used value first.
    var values: [String]
}
