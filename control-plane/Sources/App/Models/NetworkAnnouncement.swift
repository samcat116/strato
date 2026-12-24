import StratoShared
import Vapor

/// How a site announces a network's private subnets to its upstream routers
/// (STR-448, ADR 0017).
enum NetworkAnnouncementKind: String, Codable, Sendable {
    /// Plain routes, in the one routing table that the outside has. Subnets of
    /// different projects can't overlap there.
    case routes

    var wireType: NetworkAnnouncementType {
        switch self {
        case .routes: .routes
        }
    }
}

/// Full-replace (PUT) semantics: without a `type` the network isn't announced.
struct SetNetworkAnnouncementRequest: Content {
    let type: NetworkAnnouncementKind?
}
