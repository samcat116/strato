import Fluent
import Foundation
import SQLKit
import Vapor

/// Which label keys are locked, and what that takes (issue #1842).
enum LabelKeyLocks {
    /// The locks that apply along a chain, the ones from higher up first.
    ///
    /// - Parameter keys: only the locks of these keys, or nil for all.
    static func along(
        _ chain: [IAMNode], keys: Set<String>? = nil, on db: any Database
    ) async throws -> [LabelKeyLock] {
        guard keys?.isEmpty != true else { return [] }
        let organizations = chain.filter { $0.type == .organization }.map(\.id)
        let folders = chain.filter { $0.type == .organizationalUnit }.map(\.id)
        guard !organizations.isEmpty || !folders.isEmpty else { return [] }

        let query = LabelKeyLock.query(on: db).group(.or) { place in
            if !organizations.isEmpty {
                place.group(.and) { atOrganization in
                    atOrganization.filter(\.$organizationID ~~ organizations).filter(\.$folderID == nil)
                }
            }
            if !folders.isEmpty { place.filter(\.$folderID ~~ folders) }
        }
        if let keys { query.filter(\.$key ~~ keys) }
        let height = Dictionary(chain.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return try await query.all().sorted {
            (height[$1.place] ?? 0, $0.key) < (height[$0.place] ?? 0, $1.key)
        }
    }

    /// Locks `keys` at an organization or folder. The ones that are locked there
    /// already stay as they are.
    ///
    /// - Returns: the keys that weren't locked there before.
    static func lock(
        _ keys: some Sequence<String>, at place: IAMNode, createdBy: UUID?, on db: any Database
    ) async throws -> [String] {
        let folderID: UUID?
        let organizationID: UUID
        switch place.type {
        case .organization:
            folderID = nil
            organizationID = place.id
        case .organizationalUnit:
            guard let folder = try await OrganizationalUnit.find(place.id, on: db) else {
                throw Abort(.notFound, reason: "Folder not found")
            }
            folderID = place.id
            organizationID = folder.$organization.id
        default:
            throw Abort(.badRequest, reason: "A label key can be locked at an organization or a folder")
        }
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        var locked: [String] = []
        for key in Set(keys).sorted() {
            // Two people can lock the same key at once, or one twice.
            let added = try await sql.raw(
                """
                INSERT INTO label_key_locks (id, organization_id, folder_id, key, created_by, created_at)
                VALUES (\(bind: UUID()), \(bind: organizationID), \(bind: folderID), \(bind: key),
                    \(bind: createdBy), now())
                ON CONFLICT DO NOTHING RETURNING key
                """
            ).first()
            if added != nil { locked.append(key) }
        }
        return locked
    }

    /// Which of `keys` something in `place` has as a label.
    static func used(_ keys: Set<String>, in place: IAMNode, on db: any Database) async throws -> [String] {
        guard !keys.isEmpty else { return [] }
        struct Row: Decodable { let key: String }
        let queries = try await LabeledRows.of(place, on: db).map { rows -> SQLQueryString in
            """
            SELECT key FROM \(ident: rows.table), jsonb_object_keys(labels) AS key
            WHERE \(rows.condition) AND key = ANY(\(bind: Array(keys)))
            """
        }
        guard !queries.isEmpty else { return [] }
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        return try await sql.raw("\(queries.joined(separator: " UNION ")) ORDER BY key")
            .all(decoding: Row.self).map(\.key)
    }

    /// Keeps what `node` is in from being moved until the transaction ends, and
    /// returns the live chain of `node`. A move holds the same rows (`holdSubtree`),
    /// so one of the two sees what the other did.
    @discardableResult
    static func holdPlace(of node: IAMNode, on db: any Database) async throws -> [IAMNode] {
        try await holdPlace(of: node, skipping: 1, on: db)
    }

    /// The same for something new in `container`.
    static func holdPlace(in container: IAMNode, on db: any Database) async throws -> [IAMNode] {
        try await holdPlace(of: container, skipping: 0, on: db)
    }

    /// Refuses unless `locks` has every lock of `keys` along a chain that is held.
    static func requireOnly(
        _ locks: Set<UUID>, along chain: [IAMNode], keys: Set<String>, on db: any Database
    ) async throws {
        let applying = try await along(chain, keys: keys, on: db)
        guard try applying.allSatisfy({ try locks.contains($0.requireID()) }) else { throw changedPlace }
    }

    private static func holdPlace(
        of node: IAMNode, skipping skipped: Int, on db: any Database
    ) async throws -> [IAMNode] {
        func container(_ chain: [IAMNode]) -> IAMNode? {
            chain.dropFirst(skipped).first { $0.type == .project || $0.type == .organizationalUnit }
        }
        guard db.inTransaction, let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Changing labels takes a transaction")
        }
        guard let place = container(try await IAMResourceTree.ancestors(of: node, on: db)) else {
            return try await IAMResourceTree.ancestors(of: node, on: db)
        }
        let table = place.type == .project ? Project.schema : OrganizationalUnit.schema
        try await sql.raw("SELECT id FROM \(ident: table) WHERE id = \(bind: place.id) FOR KEY SHARE").run()
        let chain = try await IAMResourceTree.ancestors(of: node, on: db)
        guard container(chain) == place else { throw changedPlace }
        return chain
    }

    /// Waits for every label change in a project or folder that is about to move,
    /// and keeps new ones out until the transaction ends.
    fileprivate static func holdSubtree(of node: IAMNode, on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        guard node.type == .organizationalUnit else {
            return try await sql.raw("SELECT id FROM projects WHERE id = \(bind: node.id) FOR UPDATE").run()
        }
        guard let folder = try await OrganizationalUnit.find(node.id, on: db) else { return }
        let folders =
            [node.id] + (try await OrganizationalUnit.descendants(ofPath: folder.path, on: db)).compactMap(\.id)
        try await sql.raw(
            "SELECT id FROM organizational_units WHERE id = ANY(\(bind: folders)) ORDER BY id FOR UPDATE"
        ).run()
        try await sql.raw(
            "SELECT id FROM projects WHERE organizational_unit_id = ANY(\(bind: folders)) ORDER BY id FOR UPDATE"
        ).run()
    }

    private static var changedPlace: Abort {
        Abort(
            .conflict,
            reason:
                "A label of this was just locked, or this was moved to where one is. Nothing was saved. Load it again and retry."
        )
    }

    /// The keys whose value differs, so what a request adds, changes or removes.
    static func changed(from old: [String: String], to new: [String: String]) -> Set<String> {
        Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
    }
}

/// The labeled rows of one table that are in a place, which is in it itself.
struct LabeledRows {
    let table: String
    let type: IAMNodeType
    let condition: SQLQueryString

    /// Everything with labels in an organization, folder or project.
    static func of(_ place: IAMNode, on db: any Database) async throws -> [LabeledRows] {
        var organizations: [UUID] = []
        var folders: [UUID] = []
        var projects: [UUID] = []
        switch place.type {
        case .organization:
            organizations = [place.id]
            folders = try await OrganizationalUnit.query(on: db).filter(\.$organization.$id == place.id).all()
                .compactMap(\.id)
        case .organizationalUnit:
            guard let folder = try await OrganizationalUnit.find(place.id, on: db) else { return [] }
            folders =
                [place.id] + (try await OrganizationalUnit.descendants(ofPath: folder.path, on: db)).compactMap(\.id)
        case .project:
            projects = [place.id]
        default:
            throw Abort(.badRequest, reason: "Name an organization, a folder or a project")
        }
        if place.type != .project {
            projects = try await Project.query(on: db).group(.or) { parent in
                parent.filter(\.$organization.$id ~~ organizations)
                parent.filter(\.$organizationalUnit.$id ~~ folders)
            }.all().compactMap(\.id)
        }

        let scoped: SQLQueryString =
            "(organization_id = ANY(\(bind: organizations)) OR organizational_unit_id = ANY(\(bind: folders)))"
        return RecordLabelChanges.tables.map { table in
            let condition: SQLQueryString =
                switch table.type {
                case .organization: "id = ANY(\(bind: organizations))"
                case .organizationalUnit: "id = ANY(\(bind: folders))"
                case .project: "id = ANY(\(bind: projects))"
                case .site, .agent: scoped
                case .dnsRecord: "zone_id IN (SELECT id FROM dns_zones WHERE project_id = ANY(\(bind: projects)))"
                default: "project_id = ANY(\(bind: projects))"
                }
            return LabeledRows(table: table.name, type: table.type, condition: condition)
        }
    }

    /// How many resources of each type in `place` lack the label. The place
    /// itself doesn't count.
    static func coverage(
        of key: String, in place: IAMNode, on db: any Database
    ) async throws -> [LabelCoverageResponse.Item] {
        struct Row: Decodable {
            let type: String
            let total: Int
            let missing: Int
        }
        let queries = try await of(place, on: db).map { rows -> SQLQueryString in
            """
            SELECT \(bind: rows.type.rawValue)::text AS type, count(*) AS total,
                count(*) FILTER (WHERE NOT jsonb_exists(labels, \(bind: key))) AS missing
            FROM \(ident: rows.table) WHERE \(rows.condition) AND id <> \(bind: place.id)
            """
        }
        guard !queries.isEmpty else { return [] }
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        return try await sql.raw("SELECT * FROM (\(queries.joined(separator: " UNION ALL "))) counts WHERE total > 0")
            .all(decoding: Row.self).compactMap { row in
                IAMNodeType(rawValue: row.type).map {
                    LabelCoverageResponse.Item(resourceType: $0, total: row.total, missing: row.missing)
                }
            }.sorted { $0.resourceType.rawValue < $1.resourceType.rawValue }
    }
}

extension Request {
    /// Refuses unless the caller manages the labels at every place that locks one
    /// of `keys` for `node`.
    ///
    /// - Parameter change: what the caller tried, for the refusal, which says
    ///   that it takes the label action there.
    /// - Returns: the locks, all of which the caller may pass.
    @discardableResult
    func requireLabelLocksAllow(_ keys: Set<String>, at node: IAMNode, _ change: String) async throws -> Set<UUID> {
        guard !keys.isEmpty else { return [] }
        let chain = try await IAMResourceTree.resolve(node, cache: iamCache, on: db).chain
        return try await requireLabelLocksAllow(try await LabelKeyLocks.along(chain, keys: keys, on: db), change)
    }

    @discardableResult
    private func requireLabelLocksAllow(_ locks: [LabelKeyLock], _ change: String) async throws -> Set<UUID> {
        for lock in locks {
            guard try await !can(IAMRoleRegistry.labelAction, on: lock.place) else { continue }
            let place = try await LabelLockResponse.Place.describe([lock], on: db)[lock.place]
            throw Abort(
                .forbidden,
                reason:
                    "The label '\(lock.key)' is locked at \(place?.description ?? "a place above"). \(change) takes '\(IAMRoleRegistry.labelAction)' there. Nothing was saved."
            )
        }
        return Set(try locks.map { try $0.requireID() })
    }

    /// Refuses to copy something with the labels `keys` to a place that locks one
    /// of them, for the same reason as `requireLabelLocksAllowMove`. A lock that
    /// holds at the source too is no obstacle: the label is in its reach already.
    ///
    /// - Returns: every lock of `keys` at the destination. Each was checked, or
    ///   holds at the source too.
    func requireLabelLocksAllowCopy(
        of keys: Set<String>, from: IAMNode, to: IAMNode
    ) async throws -> Set<UUID> {
        guard !keys.isEmpty else { return [] }
        let chains = try await IAMResourceTree.resolve(Array(Set([from, to])), cache: iamCache, on: db)
        let old = chains[from]?.chain ?? []
        let locks = try await LabelKeyLocks.along(chains[to]?.chain ?? [], keys: keys, on: db)
        try await requireLabelLocksAllow(
            locks.filter { !old.contains($0.place) }, "Copying something with it in")
        return Set(try locks.map { try $0.requireID() })
    }

    /// Refuses to move a project or folder to a place that locks a label key
    /// which something in it carries. The value was set where the key wasn't
    /// locked, so moving it in would be a way around the lock.
    ///
    /// - Returns: what the move has to `confirm` in its transaction.
    func requireLabelLocksAllowMove(
        of node: IAMNode, from: [IAMNode], to: [IAMNode]
    ) async throws -> AuthorizedLabelMove {
        let entered = to.filter { !from.contains($0) }
        let locks = try await LabelKeyLocks.along(entered, on: db)
        guard !locks.isEmpty else { return AuthorizedLabelMove(node: node, entered: entered, locks: []) }
        let used = Set(try await LabelKeyLocks.used(Set(locks.map(\.key)), in: node, on: db))
        let allowed = try await requireLabelLocksAllow(
            locks.filter { used.contains($0.key) }, "Moving something with it in")
        return AuthorizedLabelMove(node: node, entered: entered, locks: allowed)
    }
}

/// A move that the label locks at its destination allowed, for the labels that
/// were in what moves when they were asked.
struct AuthorizedLabelMove: Sendable {
    fileprivate let node: IAMNode
    /// The places it is in after the move and wasn't before.
    fileprivate let entered: [IAMNode]
    fileprivate let locks: Set<UUID>

    /// Refuses with `409` when something in it got a label since that is locked
    /// there, and keeps out new ones until the move is committed.
    func confirm(on db: any Database) async throws {
        let applying = try await LabelKeyLocks.along(entered, on: db)
            .filter { try !locks.contains($0.requireID()) }
        guard !applying.isEmpty else { return }
        try await LabelKeyLocks.holdSubtree(of: node, on: db)
        let used = try await LabelKeyLocks.used(Set(applying.map(\.key)), in: node, on: db)
        guard let key = used.first else { return }
        throw Abort(
            .conflict,
            reason: "Something in it just got the label '\(key)', which is locked there. Nothing was moved. Try again.")
    }
}
