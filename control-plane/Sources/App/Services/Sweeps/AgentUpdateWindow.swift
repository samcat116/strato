import Fluent
import Foundation
import SQLKit
import StratoShared

/// How many hosts the automatic updates may restart at once (#2274). The default
/// is one; an administrator can allow more.
struct AgentUpdateLimits: Sendable, Equatable {
    /// Hosts of the whole fleet.
    let hosts: Int
    /// Hosts of one site, in percent of them. One is always allowed.
    let sitePercent: Int

    static let serial = AgentUpdateLimits()

    init(hosts: Int = 1, sitePercent: Int = 10) {
        self.hosts = hosts
        self.sitePercent = sitePercent
    }

    init(configuration: ControlPlaneConfiguration) {
        self.init(
            hosts: configuration.int(.agentUpdateHostsAtOnce), sitePercent: configuration.int(.agentUpdateSitePercent))
    }
}

/// Which agents are being updated right now, and who may join them.
///
/// Read from the agents' rows each time. The sweep's lock is in Valkey and gives
/// way when that is down, so the sweep reads this again in the transaction that
/// assigns an update, under `AdvisoryLockNamespace.agentUpdate`.
struct AgentUpdateWindow: Sendable {
    /// One artifact of a release. That it works says nothing about the others.
    struct Platform: Hashable, Sendable {
        let operatingSystem: String?
        let architecture: String?
    }

    struct Member: Sendable {
        let id: UUID
        let siteID: UUID
        let platform: Platform
    }

    let limits: AgentUpdateLimits
    /// Updates that somebody asked for by hand count too.
    var inFlight: [Member]
    /// Whether an automatic update failed and nobody has looked at it yet.
    let isHalted: Bool
    /// The platforms with an agent that passed its verification at the target version.
    let provenPlatforms: Set<Platform>
    let networkControllers: Set<UUID>
    let hostsPerSite: [UUID: Int]

    /// The agent whose turn is next. The one that tries out a release better isn't
    /// the network controller of its site.
    func next(among agents: [Agent]) -> Agent? {
        let permitted = agents.lazy.filter { permits($0) }
        guard limits.hosts > 1, inFlight.isEmpty, provenPlatforms.isEmpty else { return permitted.first }
        return permitted.first { $0.id.map(networkControllers.contains) == false } ?? permitted.first
    }

    func permits(_ agent: Agent) -> Bool {
        guard !isHalted, inFlight.count < limits.hosts, let id = agent.id else { return false }
        guard !inFlight.isEmpty else { return true }

        let platform = Self.platform(of: agent)
        if !provenPlatforms.contains(platform) {
            // One host goes first, alone. Once a platform is proven, the first
            // host of another one doesn't have to wait for the whole fleet.
            guard !provenPlatforms.isEmpty, !inFlight.contains(where: { $0.platform == platform }) else {
                return false
            }
        }
        if networkControllers.contains(id), inFlight.contains(where: { networkControllers.contains($0.id) }) {
            return false
        }
        let site = agent.$site.id
        let allowed = max(1, (hostsPerSite[site] ?? 0) * limits.sitePercent / 100)
        return inFlight.count { $0.siteID == site } < allowed
    }

    mutating func start(_ agent: Agent) throws {
        inFlight.append(
            Member(id: try agent.requireID(), siteID: agent.$site.id, platform: Self.platform(of: agent)))
    }

    private static func platform(of agent: Agent) -> Platform {
        Platform(operatingSystem: agent.operatingSystem, architecture: agent.architecture)
    }
}

extension AgentUpdateWindow {
    private struct AssignedRow: Decodable {
        let id: UUID
        let site_id: UUID
        let operating_system: String?
        let architecture: String?
        let version: String
        let update_desired_version: String
        let manual: Bool
        let failed: Bool
        let has_clock: Bool
    }

    private struct VerifiedRow: Decodable {
        let operating_system: String?
        let architecture: String?
        let version: String
        let update_verified_version: String
    }

    private struct SiteRow: Decodable {
        let site_id: UUID
        let hosts: Int
    }

    static func load(target: String, limits: AgentUpdateLimits, on db: any Database) async throws -> Self {
        let sql = try db.requireSQL()
        let assigned = try await sql.raw(
            """
            SELECT id, site_id, operating_system, architecture, version, update_desired_version,
                   COALESCE(update_assignment_source, '') = \(bind: AgentUpdateAssignmentSource.manual.rawValue)
                       AS manual,
                   update_failure_reason IS NOT NULL AS failed,
                   update_attempted_at IS NOT NULL AS has_clock
            FROM agents WHERE update_desired_version IS NOT NULL
            """
        ).all(decoding: AssignedRow.self)
        // A parked agent has no clock until it starts at the new version.
        let inFlight = assigned.filter { row in
            !row.failed
                && (row.has_clock
                    || !AgentVersionTarget.updateAvailable(
                        agentVersion: row.version, target: row.update_desired_version))
        }.map { row in
            Member(
                id: row.id, siteID: row.site_id,
                platform: Platform(operatingSystem: row.operating_system, architecture: row.architecture))
        }
        let isHalted = assigned.contains { $0.failed && !$0.manual }
        // One at a time needs none of the rest.
        guard limits.hosts > 1 else {
            return Self(
                limits: limits, inFlight: inFlight, isHalted: isHalted, provenPlatforms: [],
                networkControllers: [], hostsPerSite: [:])
        }

        let verified = try await sql.raw(
            """
            SELECT DISTINCT operating_system, architecture, version, update_verified_version
            FROM agents WHERE update_verified_version IS NOT NULL
            """
        ).all(decoding: VerifiedRow.self)
        let canonicalTarget = AgentVersionTarget.canonical(target)
        let proven = verified.filter {
            AgentVersionTarget.canonical($0.update_verified_version) == canonicalTarget
                && AgentVersionTarget.canonical($0.version) == canonicalTarget
        }.map { Platform(operatingSystem: $0.operating_system, architecture: $0.architecture) }
        let controllers = try await sql.raw(
            "SELECT network_controller_agent_id AS id FROM sites WHERE network_controller_agent_id IS NOT NULL"
        ).all(decodingColumn: "id", as: UUID.self)
        let sites = try await sql.raw("SELECT site_id, count(*) AS hosts FROM agents GROUP BY site_id")
            .all(decoding: SiteRow.self)
        return Self(
            limits: limits, inFlight: inFlight, isHalted: isHalted, provenPlatforms: Set(proven),
            networkControllers: Set(controllers),
            hostsPerSite: Dictionary(uniqueKeysWithValues: sites.map { ($0.site_id, $0.hosts) }))
    }
}
