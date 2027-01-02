import Fluent
import SQLKit
import StratoShared
import Vapor

/// Operational lifecycle of a `Site`. String-backed so it stores as a plain
/// column and round-trips over JSON as a stable slug.
enum SiteStatus: String, Codable, CaseIterable, Sendable {
    /// Normal operation — the default for a newly created site.
    case active
    /// Being wound down: operators should stop placing new capacity here.
    case draining
    /// Temporarily out for planned work.
    case maintenance
    /// Retired; kept for history rather than deleted.
    case decommissioned
}

/// A site (availability zone): a group of agents whose hypervisors share a
/// routable underlay and one OVN deployment (NB/SB/northd). A logical network
/// pinned to a site spans that site's nodes over geneve; the site is the OVN
/// blast radius.
///
/// Exactly one agent per site is the **network controller** — the single
/// topology writer for the site's shared northbound DB (switches, routers,
/// NAT, teardown). Every agent in the site still connects to the shared NB to
/// bind its own VMs' ports, but only the controller receives the site's full
/// network list with `networksAuthoritative = true`. The control plane stays
/// out of OVN entirely: it orchestrates over the agent WebSocket, and agents
/// dial out, so nothing here requires inbound reachability to a customer site.
///
/// Agents without a site keep the legacy single-node model: a private local
/// NB they are always authoritative over.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Site: Model, Content, @unchecked Sendable {
    static let schema = "sites"

    @OptionalField(key: "burstable_resource_class")
    var burstableResourceClass: WorkloadResourceClassSnapshot?

    func resourceClasses() throws -> [WorkloadResourceClassSnapshot] {
        let siteID = try requireID()
        return [
            try WorkloadResourceClassSnapshot(
                classID: WorkloadResourceClassSnapshot.guaranteedID,
                siteID: siteID, revision: 1, policy: .guaranteed),
            try burstableResourceClass
                ?? WorkloadResourceClassSnapshot(
                    classID: WorkloadResourceClassSnapshot.burstableID, siteID: siteID, revision: 1, policy: .burstable),
        ]
    }

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @OptionalField(key: "description")
    var description: String?

    /// Operational lifecycle of the availability zone. Advisory today (nothing
    /// in scheduling reads it yet), but it gives operators a first-class way to
    /// quiesce a site — `draining`/`maintenance` mark "don't grow this zone"
    /// without deleting it, and `decommissioned` records a retired zone that is
    /// kept for history. Defaults to `active`.
    @Enum(key: "status")
    var status: SiteStatus

    // MARK: Location (advisory)
    //
    // A site is a logical OVN blast radius, not necessarily a physical place,
    // so every location field is optional and purely descriptive: map display,
    // "nearest zone" hints, region grouping. Nothing here is authoritative
    // infrastructure — an operator can leave it all unset.

    /// Decimal degrees, WGS84, range −90…90. Paired with `longitude`.
    @OptionalField(key: "latitude")
    var latitude: Double?

    /// Decimal degrees, WGS84, range −180…180. Paired with `latitude`.
    @OptionalField(key: "longitude")
    var longitude: Double?

    /// Human-readable location ("Equinix DC1, Ashburn VA") — lat/long alone is
    /// unreadable in a UI, and many logical zones have a place name but no
    /// meaningful coordinates.
    @OptionalField(key: "location_label")
    var locationLabel: String?

    /// Short operator-defined region/zone slug (e.g. `us-east-1`) for compact
    /// display and future affinity rules. Free-form; not validated against any
    /// canonical region list.
    @OptionalField(key: "region_code")
    var regionCode: String?

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    /// The agent that authors the site's shared OVN NB topology. Claimed by the
    /// site's first OVN-capable member (`SiteNetworkAuthority.designateIfUnset`)
    /// and changeable by the operator through `PUT /api/sites/:id`. While unset
    /// — or while the designated agent is offline or no longer able to author —
    /// no agent in the site reconciles network topology: VMs still place and
    /// their ports bind, but switches/routers won't be realized, which is why
    /// the preconditions built on `SiteNetworkAuthority.refusal` reject new
    /// topology-dependent work rather than accept a 202 that can't complete.
    @OptionalParent(key: "network_controller_agent_id")
    var networkControllerAgent: Agent?

    /// The fencing token of the current controller's tenure (STR-378), sent
    /// to the controller with its authoritative topology. Maintained by the
    /// database: every change to `network_controller_agent_id` draws a larger
    /// value in the same statement (see `AddSiteNetworkControllerEpoch`), so a
    /// row read here carries the epoch of the designation read with it. Never
    /// assign it from Swift. Nil only on a model that was not read back.
    @OptionalField(key: "network_controller_epoch")
    var networkControllerEpoch: Int64?

    /// The part of the provider subnet that project routers get their uplink
    /// addresses from (STR-425). Nil on a site that uses the one address in its
    /// agents' `[ovn_uplink]` configuration. Written only by
    /// `SiteUplinkAddressService.setRange`.
    @OptionalField(key: "uplink_cidr")
    var uplinkCIDR: String?

    @OptionalField(key: "uplink_cidr6")
    var uplinkCIDR6: String?

    /// How often an operator asked to move the site's project routers to the
    /// shared uplink switch. The network controller tries once for each.
    /// Written only by `SiteUplinkAddressService.requestMove`.
    @Field(key: "uplink_move_attempt")
    var uplinkMoveAttempt: Int

    /// How the site's hosts reach the outside network (STR-433). Nil on a site
    /// that takes its uplink from its agents' configuration. These fields are
    /// written only by `SiteUplinkService.update`.
    @OptionalField(key: "uplink_type")
    var uplinkType: SiteUplinkKind?

    /// The outside network's gateway with its prefix. Set whenever the type is.
    @OptionalField(key: "uplink_gateway")
    var uplinkGateway: String?

    @OptionalField(key: "uplink_gateway6")
    var uplinkGateway6: String?

    @OptionalField(key: "nat64")
    var nat64: SiteNAT64?

    @OptionalField(key: "nat64_prefix")
    var nat64Prefix: String?

    /// The AS number a routed site's hosts share. Nothing sets it yet, because
    /// routed sites are not available.
    @OptionalField(key: "uplink_as_number")
    var uplinkASNumber: Int64?

    /// The hosts that may carry a project's outbound traffic. Nil allows every
    /// host. May name agents that have left the site.
    @OptionalField(key: "uplink_gateway_host_ids")
    var uplinkGatewayHostIDs: [UUID]?

    @OptionalField(key: "uplink_revision")
    var uplinkRevision: UUID?

    @OptionalField(key: "gateway_handoff")
    var gatewayHandoff: GatewayHandoff?

    /// The address that the hosts of a peered site share (STR-447). Set on every
    /// peered site and on no other.
    @OptionalField(key: "uplink_shared_address")
    var uplinkSharedAddress: String?

    @OptionalField(key: "uplink_shared_address6")
    var uplinkSharedAddress6: String?

    /// The password for sessions between the hosts of a peered site, encrypted
    /// by `SecretsEncryptionService`. API responses never include it.
    @OptionalField(key: "uplink_peer_secret")
    var uplinkPeerSecret: String?

    /// Owning organization (exactly one of organization / organizational
    /// unit). All agents in a site must share the site's root organization —
    /// a site is one OVN deployment, and dedicated capacity must not mix
    /// tenants on a shared SDN.
    @OptionalParent(key: "organization_id")
    var organization: Organization?

    @OptionalParent(key: "organizational_unit_id")
    var organizationalUnit: OrganizationalUnit?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String? = nil,
        status: SiteStatus = .active,
        latitude: Double? = nil,
        longitude: Double? = nil,
        locationLabel: String? = nil,
        regionCode: String? = nil,
        labels: [String: String] = [:],
        annotations: [String: String] = [:],
        networkControllerAgentID: UUID? = nil,
        organizationScope: OrganizationScope? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.status = status
        self.latitude = latitude
        self.longitude = longitude
        self.locationLabel = locationLabel
        self.regionCode = regionCode
        self.labels = labels
        self.annotations = annotations
        self.$networkControllerAgent.id = networkControllerAgentID
        self.$organization.id = organizationScope?.organizationID
        self.$organizationalUnit.id = organizationScope?.organizationalUnitID
        self.uplinkMoveAttempt = 0
    }

    /// The site's org-or-OU owner; nil only for rows that predate mandatory
    /// scoping and were never backfilled.
    var organizationScope: OrganizationScope? {
        get {
            if let orgID = self.$organization.id { return .organization(orgID) }
            if let ouID = self.$organizationalUnit.id { return .organizationalUnit(ouID) }
            return nil
        }
        set {
            self.$organization.id = newValue?.organizationID
            self.$organizationalUnit.id = newValue?.organizationalUnitID
        }
    }

    /// The address of `uplinkGateway`.
    var gatewayAddress: IPv4Address? { uplinkGateway.flatMap(IPv4CIDR.init)?.base }
    var gatewayAddress6: IPv6Address? { uplinkGateway6.flatMap(IPv6CIDR.init)?.base }

    /// Whether routers at the site can reach the outside over IPv6. Nil while the
    /// site has no uplink settings, because its hosts' own configuration decides
    /// then.
    var hasIPv6Uplink: Bool? {
        guard uplinkType != nil else { return nil }
        return uplinkGateway6 != nil && (uplinkCIDR == nil || uplinkCIDR6 != nil)
    }

    func rootOrganizationID(on db: Database) async throws -> UUID? {
        try await organizationScope?.rootOrganizationID(on: db)
    }
}

// MARK: - Default site

extension Site {
    /// Name of the availability zone auto-created for each organization so a
    /// brand-new org can enroll agents immediately — enrollment requires a
    /// site. Site names are globally unique and organization names are too, so
    /// composing them yields a unique, human-readable default.
    static func defaultName(forOrganizationNamed orgName: String) -> String {
        "\(orgName) Default Site"
    }

    /// Creates the organization's default site. Called when an org is created
    /// (API and bootstrap). Org-scoped and controller-less: the
    /// operator designates a network controller once nodes are enrolled.
    @discardableResult
    static func createDefault(
        forOrganization organizationID: UUID, named orgName: String, on db: Database
    ) async throws -> Site {
        let site = Site(
            name: defaultName(forOrganizationNamed: orgName),
            description: "Default availability zone for \(orgName)",
            organizationScope: .organization(organizationID)
        )
        try await site.save(on: db)
        return site
    }
}

// MARK: - DTOs

struct SiteResponse: Content {
    let resourceClasses: [WorkloadResourceClassSnapshot]
    /// Whether some online host in the site can enforce burstable limits.
    let burstableAdmissionAvailable: Bool
    /// The kinds of workload for which that is so.
    let burstableBackends: [WorkloadResourceClassBackend]
    let id: UUID
    let name: String
    let description: String?
    let status: SiteStatus
    let latitude: Double?
    let longitude: Double?
    let locationLabel: String?
    let regionCode: String?
    let labels: [String: String]
    let annotations: [String: String]
    let networkControllerAgentId: UUID?
    /// The designated controller's heartbeat-derived status; nil when the site
    /// designates none. Reported the moment the heartbeat lapses, so the site
    /// page shows a controller going quiet before the API starts refusing work.
    let networkControllerStatus: AgentStatus?
    /// Why the designation cannot author topology right now, in the same words
    /// the 409 uses; nil while it can. Non-nil means new networked workloads,
    /// site-pinned networks and floating-IP attaches in this site are being
    /// refused (issue #833).
    let networkControllerIssue: String?
    /// Whether networks can reach the outside over IPv6. Nil when only the hosts'
    /// own configuration says so.
    let hasIPv6Uplink: Bool?
    let nat64: SiteNAT64
    let organizationId: UUID?
    let organizationalUnitId: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    /// `controller` is the designated agent's row, loaded by the caller (the
    /// list endpoint batches them). Required rather than optional-with-default
    /// so no producer can accidentally report a sick controller as healthy.
    /// `burstableBackends` comes from the site's online hosts, batched the same way.
    init(
        from site: Site, controller: Agent?, burstableBackends: [WorkloadResourceClassBackend],
        at instant: ClusterInstant
    ) throws {
        let health = SiteNetworkAuthority.controllerHealth(controller: controller, at: instant)
        self.networkControllerStatus = health.status
        self.networkControllerIssue = health.issue
        self.hasIPv6Uplink = site.hasIPv6Uplink
        self.nat64 = site.nat64 ?? .off
        self.resourceClasses = try site.resourceClasses()
        self.burstableAdmissionAvailable = !burstableBackends.isEmpty
        self.burstableBackends = burstableBackends
        self.id = try site.requireID()
        self.name = site.name
        self.description = site.description
        self.status = site.status
        self.latitude = site.latitude
        self.longitude = site.longitude
        self.locationLabel = site.locationLabel
        self.regionCode = site.regionCode
        self.labels = site.labels
        self.annotations = site.annotations
        self.networkControllerAgentId = site.$networkControllerAgent.id
        self.organizationId = site.$organization.id
        self.organizationalUnitId = site.$organizationalUnit.id
        self.createdAt = site.createdAt
        self.updatedAt = site.updatedAt
    }
}

struct CreateSiteRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String?
    /// Owning scope; exactly one of the two is required.
    let organizationId: UUID?
    let organizationalUnitId: UUID?
    /// Optional lifecycle at creation; defaults to `.active` when omitted.
    let status: SiteStatus?
    let latitude: Double?
    let longitude: Double?
    let locationLabel: String?
    let regionCode: String?
    let labels: [String: String]?
    let annotations: [String: String]?

    init(
        name: String,
        description: String? = nil,
        organizationId: UUID? = nil,
        organizationalUnitId: UUID? = nil,
        status: SiteStatus? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        locationLabel: String? = nil,
        regionCode: String? = nil,
        labels: [String: String]? = nil,
        annotations: [String: String]? = nil
    ) {
        self.name = name
        self.description = description
        self.organizationId = organizationId
        self.organizationalUnitId = organizationalUnitId
        self.status = status
        self.latitude = latitude
        self.longitude = longitude
        self.locationLabel = locationLabel
        self.regionCode = regionCode
        self.labels = labels
        self.annotations = annotations
    }

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

/// Full-replace (PUT) semantics for descriptive fields: `description`,
/// `networkControllerAgentId`, and the location fields are all applied as
/// given, so omitting one clears it. Avoids the absent-vs-null decoding
/// ambiguity a PATCH would need.
///
/// `labels` and `annotations` work as on every other type: omitting one keeps
/// it, and an empty object clears it. Clearing labels takes a permission, which
/// leaving out a field must not ask for.
///
/// `status` is the deliberate exception: it has no natural "cleared" value and
/// resetting a drained/maintenance site to `active` on an unrelated edit would
/// be a real footgun, so an omitted `status` leaves the current value
/// unchanged. Send it explicitly to change it.
struct UpdateSiteRequest: Content, ValidatedRequestBody {
    let burstableResourcePolicy: WorkloadResourceClassPolicy?
    let description: String?
    let networkControllerAgentId: UUID?
    let status: SiteStatus?
    let latitude: Double?
    let longitude: Double?
    let locationLabel: String?
    let regionCode: String?
    let labels: [String: String]?
    let annotations: [String: String]?

    init(
        burstableResourcePolicy: WorkloadResourceClassPolicy? = nil,
        description: String? = nil,
        networkControllerAgentId: UUID? = nil,
        status: SiteStatus? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        locationLabel: String? = nil,
        regionCode: String? = nil,
        labels: [String: String]? = nil,
        annotations: [String: String]? = nil
    ) {
        self.burstableResourcePolicy = burstableResourcePolicy
        self.description = description
        self.networkControllerAgentId = networkControllerAgentId
        self.status = status
        self.latitude = latitude
        self.longitude = longitude
        self.locationLabel = locationLabel
        self.regionCode = regionCode
        self.labels = labels
        self.annotations = annotations
    }

    mutating func validate() throws {
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
        if let policy = burstableResourcePolicy, policy.kind != .burstable {
            throw Abort(.badRequest, reason: "The guaranteed resource class is immutable")
        }
    }
}

extension Site {
    enum MembershipLock: String {
        /// For a decision that rests on which agents belong to the site.
        case share = "FOR SHARE"
        /// For taking an agent out of the site. Lets a transaction that only
        /// refers to the site by foreign key go on, or two agents moving in
        /// opposite directions would wait for each other.
        case update = "FOR NO KEY UPDATE"
    }

    /// Whether the site has a network controller, once a move out of the site or
    /// a manual designation that is under way has ended. Callers of this don't
    /// wait for each other.
    ///
    /// Takes no lock if there is none: the caller then goes on to take the
    /// exclusive one, and two that both held a shared lock would deadlock there.
    /// Only a controller that leaves between the two reads can still cause that.
    /// PostgreSQL then ends all but one, and those agents register again.
    static func hasNetworkController(_ siteID: UUID, on db: any Database) async throws -> Bool {
        let sql = try db.requireSQL()
        for lock in ["", MembershipLock.share.rawValue] {
            let row = try await sql.raw(
                "SELECT network_controller_agent_id FROM sites WHERE id = \(bind: siteID) \(unsafeRaw: lock)"
            ).first()
            guard try row?.decode(column: "network_controller_agent_id", as: UUID?.self) != nil else { return false }
        }
        return true
    }

    /// Holds the site's membership still until the transaction ends.
    static func lockMembership(_ siteID: UUID, for lock: MembershipLock, on db: any Database) async throws {
        let sql = try db.requireSQL()
        try await sql.raw("SELECT id FROM sites WHERE id = \(bind: siteID) \(unsafeRaw: lock.rawValue)").run()
    }
}
