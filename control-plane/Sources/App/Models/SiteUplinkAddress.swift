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

    init() {}

    init(siteID: UUID, projectID: UUID, address: String, address6: String?) {
        self.$site.id = siteID
        self.$project.id = projectID
        self.address = address
        self.address6 = address6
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

struct SiteUplinkAddressesResponse: Content {
    struct Assignment: Content {
        let projectId: UUID
        let projectName: String
        let address: String
        let address6: String?
    }

    let cidr: String?
    let cidr6: String?
    /// Ordered by project name.
    let addresses: [Assignment]
    /// Why the site needs a range, or nil when it has one or needs none.
    let warning: String?
}
