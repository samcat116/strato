import Fluent
import StratoShared
import Vapor

/// The address one project's router holds on a site's uplink (STR-425).
///
/// A project has one router with an uplink at a site, however many networks with
/// external access it has there. Rows are kept by `SiteUplinkAddressService`.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class SiteUplinkAddress: Model, @unchecked Sendable {
    static let schema = "site_uplink_addresses"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "site_id")
    var site: Site

    @Parent(key: "project_id")
    var project: Project

    @Field(key: "address")
    var address: String

    /// Nil when the site has no IPv6 range.
    @OptionalField(key: "address6")
    var address6: String?

    /// Whether the router is on the site's shared uplink switch, as opposed to a
    /// switch of its own. Nil until the network controller has said so.
    @OptionalField(key: "on_uplink_switch")
    var onUplinkSwitch: Bool?

    /// The last `Site.uplinkMoveAttempt` that left the router where it was, and why.
    @OptionalField(key: "failed_move_attempt")
    var failedMoveAttempt: Int?

    @OptionalField(key: "move_error")
    var moveError: String?

    /// The kernel table for the project's announced networks (STR-448). Nil until
    /// it first announces one, and kept after that.
    @OptionalField(key: "route_table")
    var routeTable: Int?

    init() {}

    init(siteID: UUID, projectID: UUID, address: String, address6: String?, routeTable: Int? = nil) {
        self.$site.id = siteID
        self.$project.id = projectID
        self.address = address
        self.address6 = address6
        self.routeTable = routeTable
    }
}

// MARK: - DTOs

/// Full-replace (PUT) semantics: an omitted range is removed.
struct UpdateSiteUplinkAddressesRequest: Content, ValidatedRequestBody {
    var cidr: String?
    var cidr6: String?

    mutating func validate() throws {
        (cidr, cidr6) = try SiteUplinkAddressService.validated(self)
    }
}

/// How a project's router is connected to its site's uplink.
enum UplinkSwitchState: String, Codable, Sendable {
    /// Through a switch of its own, the layout before STR-436.
    case own
    /// Still through its own, but a move was requested.
    case moving
    /// Through the switch that the site's projects share.
    case shared
}

struct SiteUplinkAddressesResponse: Content {
    struct Assignment: Content {
        let projectId: UUID
        let projectName: String
        let address: String
        let address6: String?
        /// Nil until the site's network controller has reported it.
        let uplinkSwitch: UplinkSwitchState?
        /// Why the last move left the router on its own switch.
        let moveError: String?
    }

    let cidr: String?
    let cidr6: String?
    /// Ordered by project name.
    let addresses: [Assignment]
    /// Why the site needs a range, or nil when it has one or needs none.
    let warning: String?
}
