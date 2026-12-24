import Fluent
import SQLKit
import StratoShared
import Vapor

/// The uplink settings that a site's hosts share (STR-433, ADR 0017).
///
/// Every agent of the site gets them in its desired state. What differs between
/// hosts, such as the network card, is in each agent's own configuration.
enum SiteUplinkService {
    // MARK: - Desired state

    /// Nil when nobody has set a type for the site.
    static func desired(siteID: UUID, on db: any Database) async throws -> DesiredSiteUplink? {
        guard let site = try await Site.find(siteID, on: db), let kind = site.uplinkType,
            let gateway = site.uplinkGateway
        else { return nil }
        let pools = try await FloatingIPPool.query(on: db).filter(\.$site.$id == siteID).all().map(\.cidr)
        let ranges = [site.uplinkCIDR, site.uplinkCIDR6].compactMap { $0 }
        let hosts = try await hosts(of: siteID, on: db)
        return DesiredSiteUplink(
            type: kind.wireType, gatewayCIDR: gateway, gatewayCIDR6: site.uplinkGateway6,
            asNumber: site.uplinkASNumber.flatMap(UInt32.init(exactly:)),
            // Sorted, or an unchanged site would look changed to its agents.
            addressPools: Set(pools + ranges).sorted(),
            gatewayHosts: hosts.filter { isGatewayHost($0.id, at: site) && $0.canCarryTraffic }
                .map { SiteUplinkGatewayHost(agentId: $0.id, name: $0.name) },
            hosts: hosts.map { SiteUplinkHost(agentId: $0.id, name: $0.name, chassisName: $0.chassisName) },
            announcedNetworks: try await NetworkAnnouncementService.desired(at: site, on: db))
    }

    private static func isGatewayHost(_ id: UUID, at site: Site) -> Bool {
        site.uplinkGatewayHostIDs?.contains(id) ?? true
    }

    private struct Host: Decodable {
        let id: UUID
        let name: String
        /// Null capabilities: the agent has not registered yet, so it is not
        /// known to be too old.
        let supported: Bool?
        let chassisName: String?
        let uplinkReady: Bool?
        let administrativelyOffline: Bool

        /// Whether the host can be a gateway now. An agent that is only
        /// disconnected doesn't count against it: OVN runs without the agent, and
        /// notices by itself when the host is gone.
        var canCarryTraffic: Bool { !administrativelyOffline && uplinkReady == true && chassisName != nil }
    }

    private static func hosts(of siteID: UUID, on db: any Database) async throws -> [Host] {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw(
            """
            SELECT id, name, protocol_capabilities::jsonb
                @> to_jsonb(\(bind: AgentProtocolCompatibility.siteUplink)::text) AS supported,
                ovn_chassis_name AS "chassisName", uplink_ready AS "uplinkReady",
                administratively_offline AS "administrativelyOffline"
            FROM agents WHERE site_id = \(bind: siteID) ORDER BY name, id
            """
        ).all(decoding: Host.self)
    }

    // MARK: - Changing

    /// The request with its addresses in canonical form.
    static func validated(_ request: UpdateSiteUplinkRequest) throws -> UpdateSiteUplinkRequest {
        guard let type = request.type else {
            guard request.gateway == nil, request.gateway6 == nil, request.gatewayHostIds == nil else {
                throw Abort(.badRequest, reason: "type is required. Leave out every field to remove the settings")
            }
            return request
        }
        guard type.isAvailable else {
            throw Abort(.badRequest, reason: "This version of Strato cannot set up a site of type '\(type.rawValue)'")
        }
        guard let gateway = request.gateway.flatMap(IPv4CIDR.init), (8...30).contains(gateway.prefix),
            gateway.base != gateway.networkAddress, gateway.base.raw != gateway.networkAddress.raw | ~gateway.mask
        else {
            throw Abort(
                .badRequest, reason: "gateway must be the gateway's IPv4 address with its prefix, like 203.0.113.1/24")
        }
        var result = request
        result.gateway = "\(gateway.base)/\(gateway.prefix)"
        if let gateway6 = request.gateway6 {
            guard let gateway6 = IPv6CIDR(gateway6), (16...126).contains(gateway6.prefix),
                gateway6.base != gateway6.networkAddress
            else {
                throw Abort(
                    .badRequest,
                    reason: "gateway6 must be the gateway's IPv6 address with its prefix, like 2001:db8::1/64")
            }
            result.gateway6 = "\(gateway6.base)/\(gateway6.prefix)"
        }
        if let hostIDs = request.gatewayHostIds {
            guard !hostIDs.isEmpty else {
                throw Abort(.badRequest, reason: "gatewayHostIds must name a host. Leave it out to allow every host")
            }
            result.gatewayHostIds = Set(hostIDs).sorted { $0.uuidString < $1.uuidString }
        }
        return result
    }

    /// Set or remove the site's settings, from a validated request.
    static func update(_ request: UpdateSiteUplinkRequest, siteID: UUID, on db: any Database) async throws {
        // Same order of locks as a change of the address range.
        let advanced = try await SiteUplinkAddressService.advanceExternalNetworks(
            siteID: siteID, except: [], on: db)
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        guard let site = try await Site.find(siteID, on: db) else {
            throw Abort(.notFound, reason: "Site no longer exists")
        }
        if let hostIDs = request.gatewayHostIds {
            let members = Set(try await hosts(of: siteID, on: db).map(\.id))
            if let stranger = hostIDs.first(where: { !members.contains($0) }) {
                throw Abort(.badRequest, reason: "Agent \(stranger) is not a member of this site")
            }
        }
        site.uplinkType = request.type
        site.uplinkGateway = request.gateway
        site.uplinkGateway6 = request.gateway6
        site.uplinkGatewayHostIDs = request.gatewayHostIds
        try assertRangeFits(site)
        if let gateway = site.gatewayAddress?.description {
            let taken = try await FloatingIP.query(on: db).filter(\.$address == gateway)
                .join(FloatingIPPool.self, on: \FloatingIP.$pool.$id == \FloatingIPPool.$id)
                .filter(FloatingIPPool.self, \.$site.$id == siteID).count()
            guard taken == 0 else {
                throw Abort(.conflict, reason: "\(gateway) is a floating IP at this site. Release it first")
            }
        }
        try await site.save(on: db)
        _ = try await SiteUplinkAddressService.advanceExternalNetworks(siteID: siteID, except: advanced, on: db)
        // The gateway's address may have belonged to a project router.
        try await SiteUplinkAddressService.refresh(siteID: siteID, on: db)
        try await NetworkAnnouncementService.assertSiteAllowsAnnouncements(siteID: siteID, on: db)
    }

    /// On a LAN the project routers and the gateway share one subnet, so a range
    /// outside it could reach nothing.
    static func assertRangeFits(_ site: Site) throws {
        guard site.uplinkType == .lan else { return }
        if let range = site.uplinkCIDR.flatMap(IPv4CIDR.init), let gateway = site.uplinkGateway.flatMap(IPv4CIDR.init) {
            guard gateway.contains(range.base), gateway.prefix <= range.prefix else {
                throw outsideSubnet("\(range.base)/\(range.prefix)", "\(gateway.networkAddress)/\(gateway.prefix)")
            }
        }
        if let range = site.uplinkCIDR6.flatMap(IPv6CIDR.init),
            let gateway = site.uplinkGateway6.flatMap(IPv6CIDR.init)
        {
            guard gateway.contains(range.base), gateway.prefix <= range.prefix else {
                throw outsideSubnet(range.description, gateway.description)
            }
        }
    }

    private static func outsideSubnet(_ range: String, _ subnet: String) -> Abort {
        Abort(
            .conflict,
            reason: "The site's range of uplink addresses \(range) is not inside the gateway's subnet \(subnet). "
                + "To move the site to another subnet, remove the range first.")
    }

    // MARK: - Reading

    static func response(for siteID: UUID, on db: any Database) async throws -> SiteUplinkResponse {
        guard let site = try await Site.find(siteID, on: db) else { throw Abort(.notFound) }
        let hosts = try await hosts(of: siteID, on: db)
        var warnings: [String] = []
        if site.uplinkType != nil {
            let outdated = hosts.filter { $0.supported == false }.map(\.name)
            if !outdated.isEmpty {
                warnings.append(
                    "These hosts run an agent that is too old for the site's uplink settings and keep using their own: "
                        + "\(outdated.joined(separator: ", ")). Update those agents.")
            }
            if !hosts.isEmpty, !hosts.contains(where: { isGatewayHost($0.id, at: site) }) {
                warnings.append(
                    "None of the chosen gateway hosts is still a member of this site. Choose others, or allow every host."
                )
            }
        }
        let gateways = try await projectGateways(at: siteID, on: db)
        let agents = try await Agent.query(on: db).filter(\.$site.$id == siteID).sort(\.$name).all()
        warnings += agents.compactMap { agent in
            let uplink = agent.dependencyObservations.first { $0.id == .siteUplink }
            return uplink?.optionalReason.map { "\(agent.name) has no working uplink: \($0.message)" }
        }
        if !gateways.isEmpty, let controller = agents.first(where: { $0.id == site.$networkControllerAgent.id }),
            controller.status != .online
        {
            warnings.append(
                "The site's network controller \(controller.name) is not connected. The current gateways may be out of "
                    + "date, and changes to the gateway hosts wait for it.")
        }
        return SiteUplinkResponse(
            type: site.uplinkType, gateway: site.uplinkGateway, gateway6: site.uplinkGateway6,
            gatewayHostIds: site.uplinkGatewayHostIDs,
            hosts: hosts.map {
                .init(
                    agentId: $0.id, name: $0.name, isGatewayHost: isGatewayHost($0.id, at: site),
                    isSupported: $0.supported != false, canCarryTraffic: $0.canCarryTraffic)
            },
            projectGateways: gateways, warnings: warnings)
    }

    /// The projects at the site whose networks reach the outside, by name.
    private static func projectGateways(
        at siteID: UUID, on db: any Database
    ) async throws -> [SiteUplinkResponse.ProjectGateway] {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        // The networks of a project share a router, so any that has been reported
        // answers for all of them.
        return try await sql.raw(
            """
            SELECT p.id AS "projectId", p.name AS "projectName", a.id AS "agentId",
                COALESCE(a.name, g.chassis) AS "hostName"
            FROM (
                SELECT project_id, max(gateway_chassis) AS chassis FROM logical_networks
                WHERE site_id = \(bind: siteID) AND external_access GROUP BY project_id
            ) g
            JOIN projects p ON p.id = g.project_id
            LEFT JOIN agents a ON a.site_id = \(bind: siteID) AND a.ovn_chassis_name = g.chassis
            ORDER BY p.name, p.id
            """
        ).all(decoding: SiteUplinkResponse.ProjectGateway.self)
    }
}
