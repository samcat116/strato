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

    /// Whether the hosts' kernels route the traffic of VMs.
    var isRouted: Bool { self != .lan }
}

enum SiteNAT64: String, Codable, Sendable {
    case off, gateway, network

    static let standardPrefix = "64:ff9b::/96"
}

/// Full-replace (PUT) semantics: without a `type` the settings are removed.
struct UpdateSiteUplinkRequest: Content, ValidatedRequestBody {
    var type: SiteUplinkKind?
    /// The outside network's gateway with its prefix, e.g. `203.0.113.1/24`.
    var gateway: String?
    var gateway6: String?
    /// The AS number that the site's hosts share. Only for a BGP site, which
    /// needs it.
    var asNumber: Int64?
    /// The address that the hosts share, on their own network. Only for a peered
    /// site, which needs it, and `sharedAddress6` as well if it has `gateway6`.
    var sharedAddress: String?
    var sharedAddress6: String?
    /// The hosts that may carry a project's outbound traffic. Omit it to allow
    /// every host, including ones that join later.
    var gatewayHostIds: [UUID]?
    var nat64: SiteNAT64?
    var nat64Prefix: String?
    var uplinkRevision: UUID?
    var handoffPhase: GatewayHandoff.Phase?
    var handoffDestinationId: UUID?
    var handoffVerified: Bool?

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
        /// The host's own address on the network that the hosts of a peered site
        /// share. Nil at other sites, and for a host that can't take part.
        let address: String?
    }

    /// A route that the operator adds to the router in front of a peered site.
    struct StaticRoute: Content, Equatable {
        let destination: String
        let nextHop: String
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
    /// Nil unless it is a BGP site.
    let asNumber: Int64?
    let gatewayHostIds: [UUID]?
    let nat64: SiteNAT64
    let nat64Prefix: String?
    let sharedAddress: String?
    let sharedAddress6: String?
    /// Empty unless the site is peered and has address pools.
    let staticRoutes: [StaticRoute]
    /// The site's hosts, ordered by name.
    let hosts: [Host]
    /// The projects with outbound traffic at this site, ordered by name.
    let projectGateways: [ProjectGateway]
    /// What keeps the settings from working on every host. Empty when nothing does.
    let warnings: [String]
    let uplinkRevision: UUID?
    let handoffPhase: GatewayHandoff.Phase?
    let handoffDestinationId: UUID?
    let handoffDeadline: Int64?
}

/// Both hosts are explicitly authorized throughout preparation and placement.
/// Retirement is a separate conditional PUT, never a delayed background write.
struct GatewayHandoff: Codable, Sendable {
    enum Phase: String, Codable, Sendable { case prepare, place, retire }

    let source: UUID
    let destination: UUID
    let destinationChassis: String
    let controllerEpoch: Int64
    let phase: Phase
    let deadline: Int64

    func isCurrent(epoch: Int64?, at now: ClusterInstant) -> Bool {
        epoch == controllerEpoch && Int64(now.date.timeIntervalSince1970) < deadline
    }
}
