import Crypto
import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

struct AgentListPage: Content {
    let items: [AgentResponse]
    let total: Int?
    let limit: Int
    let offset: Int?
    let nextCursor: String?
}

// A scan can stop on a denied row. Never expose that row's timestamp or ID,
// even on a page with no visible results. Replicas share the deployment key.
private struct AgentCursor {
    let key: SymmetricKey

    init(on req: Request) async throws {
        let secret = try await AppSetting.secret(named: "agent_cursor_key", on: req.db)
        key = req.secretsEncryption.derivedKey(from: secret, purpose: "strato agent cursor v1")
    }

    func open(_ token: String) throws -> ListCursor {
        guard let data = Base64URL.decode(token), let box = try? AES.GCM.SealedBox(combined: data),
            let payload = try? AES.GCM.open(box, using: key)
        else { throw Abort(.badRequest, reason: "Invalid cursor") }
        return try ListCursor(decoding: String(decoding: payload, as: UTF8.self))
    }

    func seal(_ position: ListCursor) throws -> String {
        guard let data = try AES.GCM.seal(Data(position.encoded.utf8), using: key).combined else {
            throw Abort(.internalServerError)
        }
        return Base64URL.encode(data)
    }
}

/// Excludes the large inventory, host setup, dependency and networking reports.
private struct AgentCandidate: Decodable {
    let id: UUID
    let created_us: Int64
    let scoped: Bool
    let name: String
    let hostname: String
    let status: String
    let last_heartbeat: Date?
    let administratively_offline: Bool
    let total_cpu, available_cpu: Int
    let total_memory, available_memory, total_disk, available_disk, physical_free_disk: Int64

    func online(at instant: ClusterInstant) -> Bool {
        Agent.isOnline(lastHeartbeat: last_heartbeat, administrativelyOffline: administratively_offline, at: instant)
    }

    func health(at instant: ClusterInstant) -> AgentStatus {
        Agent.heartbeatStatus(
            AgentStatus(rawValue: status) ?? .error,
            administrativelyOffline: administratively_offline, online: online(at: instant))
    }

    static func batch(
        after cursor: ListCursor?, scope: OrganizationListFilter?, filters: [MetadataFilter],
        size: Int, on sql: any SQLDatabase
    ) async throws -> [Self] {
        // Match PostgreSQL DESC (NULLS FIRST), including legacy rows. Use
        // numeric epoch microseconds so tied timestamps round-trip exactly.
        let position: SQLQueryString = """
            COALESCE((extract(epoch from created_at AT TIME ZONE 'UTC') * 1000000)::bigint, 9223372036854775807)
            """
        var query: SQLQueryString = """
            SELECT id, \(position) AS created_us,
                (organization_id IS NOT NULL OR organizational_unit_id IS NOT NULL) AS scoped,
                name, hostname, status::text AS status, last_heartbeat, administratively_offline,
                total_cpu, available_cpu, total_memory, available_memory, total_disk, available_disk, physical_free_disk
            FROM agents WHERE TRUE
            """
        if let scope {
            query = query + " AND (organization_id = \(bind: scope.organizationID)"
            query = query + " OR organizational_unit_id = ANY(\(bind: scope.organizationalUnitIDs)))"
        }
        for filter in filters {
            let condition = try filter.predicate(on: Agent.schema)
            query = query + " AND \(condition)"
        }
        if let cursor {
            query = query + " AND (\(position), id) < (\(bind: cursor.createdMicros), \(bind: cursor.id))"
        }
        query = query + " ORDER BY created_us DESC, id DESC LIMIT \(bind: size)"
        return try await sql.raw(query).all(decoding: Self.self)
    }
}

extension AgentController {
    /// The legacy offset contract needs an exact authorized total. Cursor
    /// requests instead stop at the page boundary or the IAM scan budget.
    func listAgents(req: Request) async throws -> AgentListPage {
        let paging = try ListPaging.decode(from: req)
        let token = req.query[String.self, at: "cursor"]
        let codec: AgentCursor? = token == nil ? nil : try await AgentCursor(on: req)
        let start: ListCursor?
        if let token, !token.isEmpty, let codec {
            start = try codec.open(token)
        } else {
            start = nil
        }
        let search = req.query[String.self, at: "q"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var ids: [UUID] = []
        var total = 0
        let next = try await scanAgents(
            req, filters: req.metadataFilters(), after: start, pageSize: token == nil ? nil : paging.limit
        ) { row, instant in
            if !search.isEmpty {
                let text = "\(row.name) \(row.hostname) \(row.health(at: instant).rawValue)"
                guard text.localizedCaseInsensitiveContains(search) else { return true }
            }
            if (token != nil || total >= paging.offset) && ids.count < paging.limit { ids.append(row.id) }
            total += 1
            return token == nil || ids.count < paging.limit
        }
        let items = try await agentDetails(ids, on: req)
        return AgentListPage(
            items: items, total: token == nil ? total : nil,
            limit: paging.limit, offset: token == nil ? paging.offset : nil,
            nextCursor: try next.flatMap { try codec?.seal($0) })
    }

    /// Storage device inventory still needs the complete authorized set.
    func visibleAgents(req: Request) async throws -> [AgentResponse] {
        var ids: [UUID] = []
        _ = try await scanAgents(req, filters: []) { row, _ in
            ids.append(row.id)
            return true
        }
        return try await agentDetails(ids, on: req)
    }

    private func agentDetails(_ ids: [UUID], on req: Request) async throws -> [AgentResponse] {
        let version = AgentVersionTarget.version(configuration: req.controlPlaneConfiguration)
        var result: [AgentResponse] = []
        for start in stride(from: 0, to: ids.count, by: ListPaging.maxLimit) {
            let batch = Array(ids[start...].prefix(ListPaging.maxLimit))
            let agents = try await Agent.query(on: req.db).filter(\.$id ~~ batch).all()
            // Detail hydration can see a newer heartbeat than the candidate scan.
            let instant = try await ClusterClock.read(on: req.db)
            let byID = Dictionary(uniqueKeysWithValues: try agents.map { (try $0.requireID(), $0) })
            for id in batch {
                guard let agent = byID[id] else { continue }
                result.append(try AgentResponse(from: agent, targetVersion: version, at: instant))
            }
        }
        return result
    }

    private func scanAgents(
        _ req: Request, filters: [MetadataFilter], after start: ListCursor? = nil, pageSize: Int? = nil,
        visit: (AgentCandidate, ClusterInstant) throws -> Bool
    ) async throws -> ListCursor? {
        let scope = try await OrganizationAccessService.organizationListFilter(on: req)
        let sql = try req.db.requireSQL()
        var remaining = pageSize.map { ListPaging.cursorScanBudget(limit: $0) } ?? Int.max
        var cursor = start
        var platform: Bool?
        var batchSize = pageSize ?? ListPaging.maxLimit
        while remaining > 0 {
            try Task.checkCancellation()
            let size = min(remaining, batchSize)
            // One lookahead avoids a spurious empty page on exact boundaries.
            let rows = try await AgentCandidate.batch(
                after: cursor, scope: scope, filters: filters, size: size + 1, on: sql)
            // Each batch has its own snapshot. A heartbeat committed during
            // the walk must not look like a timestamp from the future.
            let instant = try await ClusterClock.read(on: req.db)
            let batch = rows.prefix(size)
            let readable = try await req.canFilter(
                "agent:read", on: batch.compactMap { $0.scoped ? IAMNode(type: .agent, id: $0.id) : nil })
            if platform == nil && batch.contains(where: { !$0.scoped }) {
                platform = try await req.can("agent:read", on: .platform)
            }
            for (index, row) in batch.enumerated() {
                cursor = ListCursor(createdMicros: row.created_us, id: row.id)
                let allowed = row.scoped ? readable.contains(IAMNode(type: .agent, id: row.id)) : platform == true
                guard allowed else { continue }
                if try !visit(row, instant) { return index + 1 < rows.count ? cursor : nil }
            }
            if rows.count <= size { return nil }
            remaining -= size
            batchSize = max(batchSize, 100)
        }
        return cursor
    }
}

struct AgentOverview: Content {
    struct Host: Content {
        let id: UUID
        let name: String
        let isOnline: Bool
        let resources: AgentResources

        var reserved: Double {
            let total = Double(resources.totalCpu)
            return max(0, (100 * (total - Double(resources.availableCpu)) / total).rounded())
        }
    }

    var total = 0
    var online = 0
    var firstOffline: String?
    var statusCounts: [String: Int] = [:]
    var capacity = AgentResources(
        totalCPU: 0, availableCPU: 0, totalMemory: 0, availableMemory: 0, totalDisk: 0, availableDisk: 0)
    var sample: [Host] = []
    var busiest: [Host] = []
    var names: [String: String] = [:]

    fileprivate mutating func include(_ row: AgentCandidate, namesFor ids: Set<UUID>, at instant: ClusterInstant) throws
    {
        total += 1
        statusCounts[row.health(at: instant).rawValue, default: 0] += 1
        if ids.contains(row.id) { names[row.id.uuidString.lowercased()] = row.name }
        let host = Host(
            id: row.id, name: row.name, isOnline: row.online(at: instant),
            resources: AgentResources(
                totalCPU: row.total_cpu, availableCPU: row.available_cpu,
                totalMemory: row.total_memory, availableMemory: row.available_memory,
                totalDisk: row.total_disk, availableDisk: row.available_disk, physicalFreeDisk: row.physical_free_disk))
        if sample.count < 25 { sample.append(host) }
        guard host.isOnline else {
            if firstOffline == nil { firstOffline = row.name }
            return
        }
        online += 1
        // Individual host values fit the wire type even when their sum does not.
        func sum(_ current: Int64, _ amount: Int64) throws -> Int64 {
            let (value, overflow) = current.addingReportingOverflow(amount)
            guard !overflow else {
                throw Abort(.internalServerError, reason: "Fleet capacity exceeds the supported range")
            }
            return value
        }
        capacity.totalCpu = try sum(capacity.totalCpu, host.resources.totalCpu)
        capacity.availableCpu = try sum(capacity.availableCpu, host.resources.availableCpu)
        capacity.totalMemory = try sum(capacity.totalMemory, host.resources.totalMemory)
        capacity.availableMemory = try sum(capacity.availableMemory, host.resources.availableMemory)
        capacity.totalDisk = try sum(capacity.totalDisk, host.resources.totalDisk)
        capacity.availableDisk = try sum(capacity.availableDisk, host.resources.availableDisk)
        capacity.physicalFreeDisk = try sum(capacity.physicalFreeDisk, host.resources.physicalFreeDisk)
        if row.total_cpu > 0 {
            let index = busiest.firstIndex { $0.reserved < host.reserved } ?? busiest.count
            busiest.insert(host, at: index)
            if busiest.count > 3 { busiest.removeLast() }
        }
    }
}

extension AgentController {
    func agentOverview(req: Request) async throws -> AgentOverview {
        // Resolve only the hosts referenced by the six recent VM rows.
        let keys = (req.query[String.self, at: "hosts"] ?? "").split(separator: "|")
        guard keys.count <= 6 else { throw Abort(.badRequest, reason: "At most six host IDs") }
        let ids = Set(keys.compactMap { UUID(uuidString: String($0)) })
        var overview = AgentOverview()
        _ = try await scanAgents(req, filters: req.metadataFilters()) { row, instant in
            try overview.include(row, namesFor: ids, at: instant)
            return true
        }
        return overview
    }
}
