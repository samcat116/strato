import StratoShared
import Vapor

/// How a site's hosts reach the outside network (ADR 0017).
enum SiteUplinkKind: String, Codable, Sendable {
    case lan
    case bgp
    case peered

    var wireType: SiteUplinkType {
        switch self {
        case .lan: .lan
        case .bgp: .bgp
        case .peered: .peered
        }
    }

    /// Routed sites are refused until the agent can set one up and keeps its VMs
    /// away from the hosts' own services (STR-441, STR-444).
    var isAvailable: Bool { self == .lan }
}

/// Full-replace (PUT) semantics: without a `type` the settings are removed.
struct UpdateSiteUplinkRequest: Content, ValidatedRequestBody {
    var type: SiteUplinkKind?
    /// The outside network's gateway with its prefix, e.g. `203.0.113.1/24`.
    var gateway: String?
    var gateway6: String?
    /// The hosts that may carry a project's outbound traffic. Omit it to allow
    /// every host, including ones that join later.
    var gatewayHostIds: [UUID]?

    mutating func validate() throws {
        self = try SiteUplinkService.validated(self)
    }
}

struct SiteUplinkResponse: Content {
    struct Host: Content {
        let agentId: UUID
        let name: String
        /// Whether the host may carry a project's outbound traffic.
        let isGatewayHost: Bool
        /// False when the host's agent is too old to use the site's settings.
        let isSupported: Bool
        /// Whether it can do so now: its uplink works and nobody took it offline.
        let canCarryTraffic: Bool
    }

    struct ProjectGateway: Content {
        let projectId: UUID
        let projectName: String
        /// Nil for a host outside Strato, and while there is no gateway.
        let agentId: UUID?
        /// The host that carries the project's outbound traffic now. Nil while
        /// there is none.
        let hostName: String?
    }

    let type: SiteUplinkKind?
    let gateway: String?
    let gateway6: String?
    let gatewayHostIds: [UUID]?
    /// The site's hosts, ordered by name.
    let hosts: [Host]
    /// The projects with outbound traffic at this site, ordered by name.
    let projectGateways: [ProjectGateway]
    /// What keeps the settings from working on every host. Empty when nothing does.
    let warnings: [String]
}
