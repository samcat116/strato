import Fluent
import SQLKit
import Vapor

/// The labels a place uses, for suggesting them where one is typed, so that
/// `team` doesn't also become `Team` (issue #1841):
///
/// - `GET /api/organizations/:organizationID/label-keys`
/// - `GET /api/projects/:projectID/label-keys`
///
/// The first takes `folder_id`, for something in that folder.
///
/// Each key says whether it is locked for something there and whether a rule
/// reads it (issue #1842), so that such a label doesn't end up as an annotation,
/// which no rule ever sees.
///
/// Both take `label:manage` there. Values can say things about resources the
/// caller can't read, and only somebody who may set labels has a use for them.
/// Somebody who may set them in the whole organization is told all of its labels
/// for a project too: a new project should start with the words others use.
struct LabelKeyController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.grouped("api", "organizations", ":organizationID", "label-keys").get(use: listForOrganization)
        routes.grouped("api", "projects", ":projectID", "label-keys").get(use: listForProject)
        routes.grouped("api", "projects", ":projectID", "own-labels").get(use: own)
        routes.grouped("api", "iam", "label-coverage").get(use: coverage)
    }

    /// The most key and value pairs that are returned, the most used first.
    static let maxPairs = 1000

    func listForOrganization(req: Request) async throws -> LabelKeyListResponse {
        let id = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        let organization = IAMNode(type: .organization, id: id)
        guard let folderID: UUID = try req.query.get(UUID?.self, at: "folder_id") else {
            try await req.authorize(IAMRoleRegistry.labelAction, on: organization)
            return try await Self.keys(organizationID: id, projectID: nil, for: organization, on: req)
        }
        let folder = IAMNode(type: .organizationalUnit, id: folderID)
        try await req.authorize(IAMRoleRegistry.labelAction, on: folder)
        guard try await IAMResourceTree.resolve(folder, cache: req.iamCache, on: req.db).chain.contains(organization)
        else { throw Abort(.notFound, reason: "Folder not found") }
        // The history knows the projects of its labels but not their folders, so
        // somebody who manages just a folder is told only about locks and rules.
        guard try await req.can(IAMRoleRegistry.labelAction, on: organization) else {
            return LabelKeyListResponse(items: try await Self.marked([], for: folder, on: req))
        }
        return try await Self.keys(organizationID: id, projectID: nil, for: folder, on: req)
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
            organizationID: organizationID, projectID: managesOrganization ? nil : id,
            for: IAMNode(type: .project, id: id), on: req)
    }

    /// `GET /api/projects/:projectID/own-labels`: the labels that the caller may
    /// give to something new in a project without the label permission (#2012),
    /// those that a policy there matches first. With `dns_zone_id`, for a record in
    /// that zone, which is created in the zone and not directly in the project.
    func own(req: Request) async throws -> OwnLabelListResponse {
        let project = IAMNode(
            type: .project, id: try req.requireUUIDParameter("projectID", reason: "Invalid project ID"))
        try await req.authorize("project:read", on: project)
        var container = project
        if let zoneID: UUID = try req.query.get(UUID?.self, at: "dns_zone_id") {
            container = IAMNode(type: .dnsZone, id: zoneID)
            try await req.authorize("dns:read", on: container)
            guard try await IAMResourceTree.resolve(container, cache: req.iamCache, on: req.db).chain.contains(project)
            else { throw Abort(.notFound, reason: "DNS zone not found") }
        }
        let carried = try await OwnLabels.carried(
            by: req.requireActingPrincipal(), for: container, cache: req.iamCache, on: req.db)
        func decision(_ action: String, _ labels: [String: String]) async throws -> CedarCheckDecision {
            try await PolicyUsage.asking { try await req.decision(action, on: container, newLabels: labels) }
        }
        func isBlocked(_ labels: [String: String]) async throws -> Bool {
            try await decision(IAMRoleRegistry.labelAction, labels).isBlocked
        }
        // What a block refuses isn't offered, since it would make the form fail.
        var offered: CarriedLabels = [:]
        for (key, values) in carried {
            for value in values where try await !isBlocked([key: value]) {
                offered[key, default: []].insert(value)
            }
        }
        let matched = try await OwnLabels.keys(of: offered, matchedIn: container, on: req.db)
        // With several values, only the user knows which one is meant. A block can
        // also refuse labels only together, and then the user has to choose too.
        var prefilled = offered.filter { matched.contains($0.key) && $0.value.count == 1 }.compactMapValues(\.first)
        // Several groups can also give more than a resource may have.
        if prefilled.count > Validate.maxLabels { prefilled = [:] }
        if prefilled.count > 1, try await isBlocked(prefilled) { prefilled = [:] }
        // Nor may a label that nobody asked for be what stops the user from creating.
        // The caller doesn't say what it creates, so all that can be count.
        let creating = IAMRoleRegistry.allActions.filter {
            $0.hasSuffix(":create")
                && CedarSchemaBuilder.resourceTypes(for: $0).contains(container.type.cedarEntityType)
        }
        for action in creating.sorted() where !prefilled.isEmpty {
            if try await !decision(action, prefilled).allowed, try await decision(action, [:]).allowed {
                prefilled = [:]
            }
        }
        let items = offered.sorted { $0.key < $1.key }.map {
            OwnLabelListResponse.Item(
                key: $0, values: $1.sorted(), usedInPolicies: matched.contains($0), prefill: prefilled[$0] != nil)
        }
        return OwnLabelListResponse(items: items.filter(\.usedInPolicies) + items.filter { !$0.usedInPolicies })
    }

    /// `GET /api/iam/label-coverage?nodeType=&nodeId=&key=`: how many resources in
    /// a place lack a label, for whoever writes a rule that depends on it.
    func coverage(req: Request) async throws -> LabelCoverageResponse {
        struct Query: Content {
            let nodeType: String
            let nodeId: String
            let key: String
        }
        let query = try req.query.decode(Query.self)
        let place = try IAMNode(resourceType: query.nodeType, resourceId: query.nodeId)
        guard place.type == .organization || place.type == .organizationalUnit || place.type == .project else {
            throw Abort(.badRequest, reason: "Name an organization, a folder or a project")
        }
        try Validate.labels([query.key: ""], "key")
        if try await !req.can(IAMRoleRegistry.labelAction, on: place) {
            try await req.authorize("iam:readPolicy", on: place)
        }
        return LabelCoverageResponse(
            key: query.key, items: try await LabeledRows.coverage(of: query.key, in: place, on: req.db))
    }

    /// Read from the history of labels, which has every type in one table: the
    /// last value each resource had. That includes resources deleted since.
    private static func keys(
        organizationID: UUID, projectID: UUID?, for place: IAMNode, on req: Request
    ) async throws -> LabelKeyListResponse {
        struct Row: Decodable {
            let key: String
            let value: String
        }
        guard let sql = req.db as? any SQLDatabase else { preconditionFailure("SQL required") }
        var scope: SQLQueryString = "organization_id = \(bind: organizationID)"
        if let projectID { scope = "\(scope) AND project_id = \(bind: projectID)" }
        let rows = try await sql.raw(
            """
            SELECT key, new_value AS value FROM (
                SELECT DISTINCT ON (resource_type, resource_id, key) key, new_value FROM label_changes
                WHERE \(scope) ORDER BY resource_type, resource_id, key, created_at DESC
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
        return LabelKeyListResponse(items: try await marked(items, for: place, on: req))
    }

    /// Adds what applies to something in `place`: the locks, and the keys that
    /// rules read. Those come first, used or not.
    private static func marked(
        _ items: [LabelKeyResponse], for place: IAMNode, on req: Request
    ) async throws -> [LabelKeyResponse] {
        let chain = try await IAMResourceTree.resolve(place, cache: req.iamCache, on: req.db).chain
        let locks = try await LabelLockResponse.make(try await LabelKeyLocks.along(chain, on: req.db), for: req)
        let read = try await LabelRules.keys(along: chain, on: req.db)

        var items = items
        for key in Set(locks.map(\.key)).union(read).subtracting(items.map(\.key)).sorted() {
            items.append(LabelKeyResponse(key: key, values: []))
        }
        for index in items.indices {
            let key = items[index].key
            items[index].locks = locks.filter { $0.key == key }
            items[index].usedInRules = read.contains(key)
        }
        return items.filter(\.isMarked) + items.filter { !$0.isMarked }
    }
}

struct OwnLabelListResponse: Content {
    struct Item: Content, Equatable {
        let key: String
        /// More than one when groups give different values.
        let values: [String]
        /// Whether a policy that applies in the project matches the label, so
        /// that a new resource is covered only with it.
        let usedInPolicies: Bool
        /// Whether a form can set the label by itself, along with the others that
        /// have this. The user can still take it out.
        let prefill: Bool
    }

    let items: [Item]
}

struct LabelKeyListResponse: Content {
    /// Locked keys and keys that rules read first, then the most used ones.
    let items: [LabelKeyResponse]
}

struct LabelKeyResponse: Content {
    let key: String
    /// The most used value first.
    var values: [String]
    /// The locks on it that apply to something in the place asked about. The
    /// label can be changed there by whoever can manage all of them.
    var locks: [LabelLockResponse] = []
    /// Whether a policy or guardrail that applies there reads the label.
    var usedInRules = false

    fileprivate var isMarked: Bool { usedInRules || !locks.isEmpty }
}

struct LabelCoverageResponse: Content {
    struct Item: Content {
        let resourceType: IAMNodeType
        let total: Int
        let missing: Int
    }

    let key: String
    /// The types that the place has any resources of.
    let items: [Item]
}
