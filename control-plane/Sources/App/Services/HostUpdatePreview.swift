import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// The question what an update to a version would do to a host, and the answer
/// of the host's agent once it is there (#2136).
///
/// Stored on the agent's row. A row that can't be decoded doesn't load at all, so
/// later versions may only add optional fields.
struct HostUpdatePreview: Codable, Sendable {
    struct Obstacle: Content, Equatable {
        let summary: String
        /// The step in `hostSetup` that clears it.
        let changeId: String?
        /// Whether only an update that sets the host up first runs into this.
        var stopsHostSetup: Bool?
    }

    let version: String
    /// Names the question. The agent answers each one once.
    let requestedAtMs: Int64
    var answeredAt: Date?
    var hostSetup: HostSetupReport?
    var obstacles: [Obstacle]?
    var failure: String?

    /// How long an agent has. It downloads some 50 MB first.
    static let timeout: TimeInterval = 600

    init(version: String, at instant: ClusterInstant) {
        self.version = version
        requestedAtMs = Int64(instant.date.timeIntervalSince1970 * 1000)
    }

    func isOpen(at instant: ClusterInstant) -> Bool {
        answeredAt == nil && instant.date.timeIntervalSince1970 - Double(requestedAtMs) / 1000 < Self.timeout
    }

    // Both write only this column, and only over the question that they know: a
    // heartbeat and a request can meet on the row.

    /// Asks the agent, unless it is already looking into the same version or has
    /// a newer question. Requests can overtake each other, and an agent ignores
    /// what is older than its last question.
    ///
    /// - Returns: Whether it asks.
    func request(from agentID: UUID, at instant: ClusterInstant, on db: any Database) async throws -> Bool {
        let expired = requestedAtMs - Int64(Self.timeout * 1000)
        return try await db.requireSQL().raw(
            """
            UPDATE agents SET update_preview = \(bind: try json())::jsonb
            WHERE id = \(bind: agentID) AND NOT COALESCE(
                (update_preview::jsonb->>'requestedAtMs')::bigint >= \(bind: requestedAtMs)
                    OR update_preview::jsonb->>'version' = \(bind: version)
                    AND update_preview::jsonb->>'answeredAt' IS NULL
                    AND (update_preview::jsonb->>'requestedAtMs')::bigint > \(bind: expired), FALSE)
            RETURNING id
            """
        ).first() != nil
    }

    func answer(
        with answer: AgentUpdatePreview, from agentID: UUID, at instant: ClusterInstant, on db: any Database
    ) async throws {
        var answered = self
        answered.answeredAt = instant.date
        answered.hostSetup = answer.hasHostSetup ? answer.hostSetup : nil
        answered.obstacles = answer.obstacles.map {
            Obstacle(
                summary: $0.summary, changeId: $0.optionalChangeID, stopsHostSetup: $0.stopsHostSetup ? true : nil)
        }
        answered.failure = answer.optionalFailure
        try await db.requireSQL().raw(
            """
            UPDATE agents SET update_preview = \(bind: try answered.json())::jsonb
            WHERE id = \(bind: agentID)
                AND (update_preview::jsonb->>'requestedAtMs')::bigint = \(bind: requestedAtMs)
            """
        ).run()
    }

    /// What would stop an update of this host.
    ///
    /// - Parameter setsUpHost: Whether the update sets the host up before it looks
    ///   for what is missing.
    func obstacles(whenUpdate setsUpHost: Bool) -> [Obstacle] {
        guard setsUpHost else { return (obstacles ?? []).filter { $0.stopsHostSetup != true } }
        let cleared = Set(hostSetup?.automaticChanges.map(\.id) ?? [])
        return (obstacles ?? []).filter { $0.changeId.map(cleared.contains) != true }
    }

    /// As Fluent would write it.
    private func json() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
}

/// What an update means for one host.
struct ReleaseHost: Content {
    enum State: String, Content {
        /// Runs the version already.
        case current
        /// Nobody has asked its agent.
        case unchecked
        case offline
        /// Its agent is too old to find out, or hasn't said what it runs on.
        case unsupported
        case checking, checked, failed
    }

    let id: UUID
    let name: String
    let version: String
    let state: State
    /// Without automatic updates an operator makes every change to the host.
    let autoUpdate: Bool
    let operatingSystem: String?
    /// Also the paused ones, which are in memory too.
    let runningVMs: Int
    let sandboxes: Int
    let checkedAt: Date?
    let hostSetup: HostSetupReport?
    let obstacles: [HostUpdatePreview.Obstacle]
    let failure: String?
}

struct ReleaseHostsResponse: Content {
    /// The version that the hosts are compared with. Nil when there is none to
    /// update to.
    let version: String?
    let hosts: [ReleaseHost]
}

/// Finds out what an update would do to each host, before anybody starts it.
struct HostUpdatePreviewService {
    let app: Application

    /// The version to look into: the new release, or else the one that agents
    /// are updated to, which some may not have reached.
    func version() async -> String? {
        if let finding = await app.releaseCheck?.current(), finding.updateAvailable { return finding.latest.version }
        return AgentVersionTarget.version(configuration: app.controlPlaneConfiguration)
    }

    func hosts(on db: any Database) async throws -> ReleaseHostsResponse {
        guard let version = await version() else { return ReleaseHostsResponse(version: nil, hosts: []) }
        let instant = try await ClusterClock.read(on: db)
        let agents = try await Agent.query(on: db).sort(\.$name).all()
        let able = try await ableAgents(on: db)
        let vms = try await counts(of: "vms", where: "status IN ('Running', 'Paused')", on: db)
        // The others have no process that could be lost.
        let sandboxes = try await counts(
            of: "sandboxes", where: "status NOT IN ('Stopped', 'Suspended', 'Exited', 'Error')", on: db)
        return ReleaseHostsResponse(
            version: version,
            hosts: try agents.map { agent in
                let id = try agent.requireID()
                let state = state(of: agent, for: version, isAble: able.contains(id), at: instant)
                let preview = [.checked, .failed].contains(state) ? agent.updatePreview : nil
                return ReleaseHost(
                    id: id, name: agent.name, version: agent.version, state: state, autoUpdate: agent.autoUpdate,
                    operatingSystem: agent.operatingSystem, runningVMs: vms[id.uuidString] ?? 0,
                    sandboxes: sandboxes[id.uuidString] ?? 0, checkedAt: preview?.answeredAt,
                    hostSetup: preview?.hostSetup,
                    obstacles: preview?.obstacles(whenUpdate: agent.updateSetsUpHost) ?? [],
                    failure: state == .failed
                        ? preview?.failure
                            ?? "The agent didn't answer within \(Int(HostUpdatePreview.timeout / 60)) minutes"
                        : nil)
            })
    }

    /// Asks every host that can say. The answers come with their heartbeats.
    func requestAll(on db: any Database) async throws {
        guard let version = await version() else {
            throw Abort(.conflict, reason: "There is no version to update to, so there is nothing to check")
        }
        let instant = try await ClusterClock.read(on: db)
        let able = try await ableAgents(on: db)
        let agents = try await Agent.query(on: db).sort(\.$name).all().filter { agent in
            able.contains(try agent.requireID()) && agent.isOnline(at: instant)
                && AgentVersionTarget.updateAvailable(agentVersion: agent.version, target: version)
        }
        // Before any host waits for a file that isn't there.
        var platforms = Set<String>()
        for agent in agents {
            guard let system = agent.hostOperatingSystem, let architecture = agent.cpuArchitecture,
                platforms.insert("\(system)/\(architecture)").inserted
            else { continue }
            _ = try await app.agentArtifactResolver.resolve(
                version: version, operatingSystem: system, architecture: architecture)
        }
        let preview = HostUpdatePreview(version: version, at: instant)
        for agent in agents {
            let id = try agent.requireID()
            if try await preview.request(from: id, at: instant, on: db) {
                await app.agentService.ringDesiredStateDoorbell(agentId: id.uuidString)
            }
        }
    }

    private func state(of agent: Agent, for version: String, isAble: Bool, at instant: ClusterInstant)
        -> ReleaseHost.State
    {
        guard AgentVersionTarget.updateAvailable(agentVersion: agent.version, target: version) else { return .current }
        if let preview = agent.updatePreview, preview.version == version {
            if preview.isOpen(at: instant) { return .checking }
            return preview.answeredAt == nil || preview.failure != nil ? .failed : .checked
        }
        guard agent.isOnline(at: instant) else { return .offline }
        return isAble ? .unchecked : .unsupported
    }

    private func ableAgents(on db: any Database) async throws -> Set<UUID> {
        Set(
            try await db.requireSQL().raw(
                """
                SELECT id FROM agents WHERE operating_system IS NOT NULL AND architecture IS NOT NULL
                    AND protocol_capabilities::jsonb @> to_jsonb(\(bind: AgentProtocolCompatibility.updatePreview)::text)
                """
            ).all(decodingColumn: "id", as: UUID.self))
    }

    private func counts(
        of table: String, where condition: String, on db: any Database
    ) async throws -> [String: Int] {
        struct Row: Decodable { let hypervisor_id: String, count: Int }
        let rows = try await db.requireSQL().raw(
            """
            SELECT hypervisor_id, COUNT(*)::int AS count FROM \(ident: table)
            WHERE hypervisor_id IS NOT NULL AND \(unsafeRaw: condition) GROUP BY hypervisor_id
            """
        ).all(decoding: Row.self)
        return Dictionary(rows.map { ($0.hypervisor_id.uppercased(), $0.count) }, uniquingKeysWith: +)
    }
}
