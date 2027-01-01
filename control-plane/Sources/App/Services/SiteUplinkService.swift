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
    static func desired(
        siteID: UUID, agentID: UUID? = nil, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> DesiredSiteUplink? {
        guard let site = try await Site.find(siteID, on: db), let kind = site.uplinkType,
            let gateway = site.uplinkGateway
        else { return nil }
        let hosts = try await hosts(of: siteID, type: kind, on: db)
        let shared = site.uplinkSharedAddress.flatMap(IPv4Address.init)
        // The oldest hosts, so that a new one changes no session between the
        // others.
        let reflectors = hosts.filter { !$0.administrativelyOffline && $0.address(near: shared) != nil }
            .sorted { $0.createdAt < $1.createdAt }.prefix(SiteUplinkPeering.maxRouteReflectors).map(\.id)
        let complete = hosts.allSatisfy { $0.hostAddresses != nil }
        var gateways = hosts.filter { isGatewayHost($0.id, at: site) && $0.canCarryTraffic(at: site) }
        if let plan = site.gatewayHandoff {
            // Preparing a translator must not add it to OVN's watch or affect DNS64.
            // A confirmed health failure still permits the other working host.
            let preferred = plan.phase == .prepare ? plan.source : plan.destination
            // Readiness follows the agent ID across restarts. The operator's
            // checks apply only to the destination chassis recorded at prepare.
            let ready = gateways.filter {
                $0.nat64Ready == true && ($0.id != plan.destination || $0.chassisName == plan.destinationChassis)
            }
            let carrying = ready.filter(\.hasGateway)
            let now = try await ClusterClock.read(on: db)
            if !plan.isCurrent(epoch: site.networkControllerEpoch, at: now), carrying.count == 1 {
                // Do not initiate a late move away from the last healthy placement.
                gateways = carrying
            } else if let host = ready.first(where: { $0.id == preferred }) {
                gateways = [host]
            } else {
                gateways = ready
            }
        }
        var desired = DesiredSiteUplink(
            type: kind.wireType, gatewayCIDR: gateway, gatewayCIDR6: site.uplinkGateway6,
            asNumber: kind == .peered
                ? SiteUplinkPeering.asNumber : site.uplinkASNumber.flatMap(UInt32.init(exactly:)),
            addressPools: try await addressPools(of: site, on: db),
            gatewayHosts:
                gateways
                .map { SiteUplinkGatewayHost(agentId: $0.id, name: $0.name) },
            hosts: hosts.map {
                SiteUplinkHost(
                    agentId: $0.id, name: $0.name, chassisName: $0.chassisName, address: $0.address(near: shared),
                    isRouteReflector: reflectors.contains($0.id) ? true : nil)
            },
            sharedAddress: site.uplinkSharedAddress, sharedAddress6: site.uplinkSharedAddress6,
            // Without it the hosts keep their sessions. Failing here would keep
            // everything else from them too.
            peerSecret: site.uplinkPeerSecret.flatMap { try? secrets.decrypt($0) },
            announcedNetworks: try await NetworkAnnouncementService.desired(at: site, on: db))
        if let mode = site.nat64, mode != .off {
            var translation = Strato_Agent_V1_DesiredTranslation()
            translation.prefix = site.nat64Prefix ?? SiteNAT64.standardPrefix
            translation.managed = mode == .gateway
            translation.runTranslator =
                mode == .gateway && complete
                && agentID.map { id in
                    isGatewayHost(id, at: site)
                        && (site.gatewayHandoff == nil || hosts.contains { $0.id == id && !$0.administrativelyOffline })
                } == true
            translation.translateAll = site.hasIPv6Uplink == false
            // Not while a host that hasn't answered yet can have a project's gateway.
            translation.synthesize =
                mode == .gateway
                ? complete && !gateways.isEmpty && gateways.allSatisfy { $0.nat64Ready == true }
                    && (kind == .lan || site.hasIPv6Uplink == true)
                : site.hasIPv6Uplink == true
            let protected =
                hosts.flatMap { $0.hostAddresses ?? [] }.compactMap { IPv4CIDR($0)?.base.description }
                + [site.uplinkSharedAddress, site.gatewayAddress?.description].compactMap { $0 }
            translation.addresses.values = mode == .gateway ? Set(protected).sorted() : []
            translation.networks.values = []
            desired.translation = translation
        }
        return desired
    }

    /// The ranges that the site's floating IPs and project routers have addresses
    /// from. Sorted, or an unchanged site would look changed to its agents.
    private static func addressPools(of site: Site, on db: any Database) async throws -> [String] {
        let pools = try await FloatingIPPool.query(on: db).filter(\.$site.$id == site.requireID()).all().map(\.cidr)
        return Set(pools + [site.uplinkCIDR, site.uplinkCIDR6].compactMap { $0 }).sorted()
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
        /// Null until the host has tried since NAT64 was turned on.
        let nat64Ready: Bool?
        let supportsNAT64: Bool?
        let hasGateway: Bool
        let isOnline: Bool
        let lastHeartbeat: Date?

        func isFresh(at now: ClusterInstant) -> Bool {
            isOnline
                && Agent.isOnline(
                    lastHeartbeat: lastHeartbeat, administrativelyOffline: administrativelyOffline, at: now)
        }

        let administrativelyOffline: Bool
        let hostAddresses: [String]?
        let createdAt: Date

        var peer: SiteUplinkPeering.Host { .init(name: name, addresses: hostAddresses) }

        func address(near shared: IPv4Address?) -> String? {
            shared.flatMap { SiteUplinkPeering.address(of: peer, near: $0) }?.base.description
        }

        /// Whether the host can be a gateway now. An agent that is only
        /// disconnected doesn't count against it: OVN runs without the agent, and
        /// notices by itself when the host is gone.
        func canCarryTraffic(at site: Site) -> Bool {
            (site.nat64 != .gateway || (canTranslate && supportsNAT64 == true)) && !administrativelyOffline
                && uplinkReady == true && chassisName != nil && supported != false
        }

        /// A host that has gateways keeps them until it answers. Hosts don't answer
        /// at the same time, and every gateway would move to the first one that
        /// does (#2298).
        private var canTranslate: Bool { nat64Ready ?? (hasGateway && isOnline) }
    }

    /// The capability that an agent needs to use a site's settings.
    private static func capability(for type: SiteUplinkKind?) -> String {
        switch type {
        case .peered: AgentProtocolCompatibility.peeredSite
        case .bgp: AgentProtocolCompatibility.bgpSite
        case .lan, nil: AgentProtocolCompatibility.siteUplink
        }
    }

    private static func hosts(
        of siteID: UUID, type: SiteUplinkKind?, on db: any Database
    ) async throws -> [Host] {
        let sql = try db.requireSQL()
        return try await sql.raw(
            """
            SELECT id, name, protocol_capabilities::jsonb
                @> to_jsonb(\(bind: capability(for: type))::text) AS supported,
                protocol_capabilities::jsonb @> to_jsonb(\(bind: AgentProtocolCompatibility.nat64)::text)
                    AS "supportsNAT64", nat64_ready AS "nat64Ready",
                EXISTS (
                    SELECT 1 FROM logical_networks
                    WHERE site_id = agents.site_id AND external_access AND gateway_chassis = ovn_chassis_name
                ) AS "hasGateway", status::text = \(bind: AgentStatus.online.rawValue) AS "isOnline",
                last_heartbeat AS "lastHeartbeat", ovn_chassis_name AS "chassisName", uplink_ready AS "uplinkReady",
                administratively_offline AS "administrativelyOffline",
                host_addresses AS "hostAddresses", COALESCE(created_at, 'epoch') AS "createdAt"
            FROM agents WHERE site_id = \(bind: siteID) ORDER BY name, id
            """
        ).all(decoding: Host.self)
    }

    // MARK: - Changing

    /// The request with its addresses in canonical form.
    static func validated(_ request: UpdateSiteUplinkRequest) throws -> UpdateSiteUplinkRequest {
        guard let type = request.type else {
            guard request.gateway == nil, request.gateway6 == nil, request.asNumber == nil,
                request.nat64 == nil, request.nat64Prefix == nil,
                request.gatewayHostIds == nil, request.sharedAddress == nil, request.sharedAddress6 == nil
            else {
                throw Abort(.badRequest, reason: "type is required. Leave out every field to remove the settings")
            }
            return request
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
        let mode = request.nat64 ?? .off
        if mode != .network, request.nat64Prefix != nil {
            throw Abort(.badRequest, reason: "Only network NAT64 accepts a custom prefix")
        }
        if mode == .network || (mode == .gateway && type.isRouted) {
            guard request.gateway6 != nil else {
                throw Abort(.badRequest, reason: "NAT64 needs an IPv6 gateway at this site")
            }
        }
        if mode == .network {
            guard let prefix = IPv6CIDR(request.nat64Prefix ?? SiteNAT64.standardPrefix),
                [32, 40, 48, 56, 64, 96].contains(prefix.prefix), prefix.base == prefix.networkAddress,
                !prefix.base.isMulticast, !prefix.base.isLinkLocal, prefix.base != IPv6Address("::")
            else { throw Abort(.badRequest, reason: "Enter an IPv6 NAT64 network with an RFC 6052 prefix length") }
            result.nat64Prefix = prefix.description
        }
        try validateASNumber(request.asNumber, for: type)
        (result.sharedAddress, result.sharedAddress6) = try sharedAddresses(request)
        if let hostIDs = request.gatewayHostIds {
            guard !hostIDs.isEmpty else {
                throw Abort(.badRequest, reason: "gatewayHostIds must name a host. Leave it out to allow every host")
            }
            result.gatewayHostIds = Set(hostIDs).sorted { $0.uuidString < $1.uuidString }
        }
        return result
    }

    private static func validateASNumber(_ number: Int64?, for type: SiteUplinkKind) throws {
        guard type == .bgp else {
            guard number == nil else {
                throw Abort(.badRequest, reason: "Only a site of type 'bgp' has an AS number")
            }
            return
        }
        // Reserved, and FRR or its neighbors refuse them: RFC 7607, 6793 and 7300.
        guard let number, (1..<4_294_967_295).contains(number), number != 23456, number != 65535 else {
            throw Abort(
                .badRequest,
                reason: "asNumber must be the AS number of the site's hosts, like 64512. Your routers need another one")
        }
    }

    private static func tooOld(_ names: [String], for type: SiteUplinkKind) -> String {
        let hosts = names.joined(separator: ", ")
        return switch type {
        case .lan:
            "These hosts run an agent that is too old for the site's uplink settings and keep using their own: "
                + "\(hosts). Update those agents."
        case .bgp:
            "These hosts run an agent that is too old for a BGP site, so their floating IPs and the site's private "
                + "networks may not be announced: \(hosts). Update those agents."
        case .peered:
            "These hosts run an agent that is too old for a peered site, so the other hosts can't reach their "
                + "floating IPs: \(hosts). Update those agents."
        }
    }

    /// Whether the agents of all hosts can do what a site of its type needs. One
    /// that has not registered yet counts as able.
    static func hasOutdatedHosts(_ site: Site, on db: any Database) async throws -> Bool {
        try await hosts(of: site.requireID(), type: site.uplinkType, on: db).contains {
            $0.supported == false || ((site.nat64 ?? .off) != .off && $0.supportsNAT64 == false)
        }
    }

    /// Refuses a host whose agent can't exchange routes at a routed site.
    static func assertCanJoin(_ site: Site, agentID: UUID, on db: any Database) async throws {
        if let mode = site.nat64, mode != .off,
            try await db.requireSQL().raw(
                """
                SELECT id FROM agents WHERE id = \(bind: agentID) AND NOT protocol_capabilities::jsonb
                    @> to_jsonb(\(bind: AgentProtocolCompatibility.nat64)::text)
                """
            ).first() != nil
        {
            throw Abort(.conflict, reason: "Update this agent before joining a site with NAT64")
        }
        guard let type = site.uplinkType, type.isRouted else { return }
        let sql = try db.requireSQL()
        let outdated = try await sql.raw(
            """
            SELECT name FROM agents WHERE id = \(bind: agentID) AND NOT protocol_capabilities::jsonb
                @> to_jsonb(\(bind: capability(for: type))::text)
            """
        ).first(decodingColumn: "name", as: String.self)
        if let outdated { throw Abort(.conflict, reason: tooOld([outdated], for: type)) }
    }

    private static func sharedAddresses(_ request: UpdateSiteUplinkRequest) throws -> (String?, String?) {
        guard request.type == .peered else {
            guard request.sharedAddress == nil, request.sharedAddress6 == nil else {
                throw Abort(.badRequest, reason: "Only a site of type 'peered' has a shared address")
            }
            return (nil, nil)
        }
        guard let shared = request.sharedAddress.flatMap(IPv4Address.init) else {
            throw Abort(
                .badRequest,
                reason: "sharedAddress must be a free IPv4 address on the hosts' own network, like 192.168.1.10")
        }
        guard (request.gateway6 == nil) == (request.sharedAddress6 == nil) else {
            throw Abort(.badRequest, reason: "gateway6 and sharedAddress6 must be set together")
        }
        guard let text = request.sharedAddress6 else { return (shared.description, nil) }
        guard let shared6 = IPv6Address(text), !shared6.isLinkLocal, !shared6.isMulticast else {
            throw Abort(
                .badRequest,
                reason: "sharedAddress6 must be a free IPv6 address on the hosts' own network, like 2001:db8::10")
        }
        return (shared.description, shared6.description)
    }

    /// Runs under the uplink admission lock with the external network generations
    /// already advanced in this transaction. A failed check rolls those bumps back.
    private static func transition(
        _ request: UpdateSiteUplinkRequest, site: Site, hosts: [Host], networks: Set<UUID>, on db: any Database
    ) async throws -> GatewayHandoff? {
        if let revision = request.uplinkRevision, revision != site.uplinkRevision {
            throw Abort(.conflict, reason: "The uplink changed. Read the current revision before retrying.")
        }
        guard let phase = request.handoffPhase else {
            guard request.handoffDestinationId == nil, request.handoffVerified == nil else {
                throw Abort(.badRequest, reason: "Specify a handoff phase.")
            }
            return nil
        }
        guard request.uplinkRevision != nil, let destination = request.handoffDestinationId,
            let ids = request.gatewayHostIds, request.type == .lan, site.uplinkType == .lan,
            request.nat64 == .gateway, site.nat64 == .gateway, request.gateway == site.uplinkGateway,
            request.gateway6 == site.uplinkGateway6
        else { throw Abort(.badRequest, reason: "A handoff needs the current revision and unchanged LAN NAT64.") }

        let now = try await ClusterClock.read(on: db)
        let seconds = Int64(now.date.timeIntervalSince1970)
        guard let epoch = site.networkControllerEpoch,
            let controller = hosts.first(where: { $0.id == site.$networkControllerAgent.id }),
            controller.isFresh(at: now), hosts.allSatisfy({ $0.hostAddresses != nil }),
            let target = hosts.first(where: { $0.id == destination }), target.isFresh(at: now),
            let chassis = target.chassisName, target.uplinkReady == true, target.supportsNAT64 == true
        else { throw Abort(.conflict, reason: "Waiting for the controller, host addresses and destination uplink.") }

        if phase == .prepare {
            guard site.gatewayHandoff == nil, let current = site.uplinkGatewayHostIDs, current.count == 1,
                let source = current.first, source != destination, Set(ids) == [source, destination],
                let old = hosts.first(where: { $0.id == source }), old.canCarryTraffic(at: site),
                old.nat64Ready == true, old.isFresh(at: now), old.chassisName != chassis
            else { throw Abort(.conflict, reason: "Authorize the working source and one new destination together.") }
            return GatewayHandoff(
                source: source, destination: destination, destinationChassis: chassis,
                controllerEpoch: epoch, phase: phase, deadline: seconds + 300)
        }

        guard let plan = site.gatewayHandoff, plan.isCurrent(epoch: epoch, at: now), plan.destination == destination,
            plan.destinationChassis == chassis, Set(site.uplinkGatewayHostIDs ?? []) == [plan.source, destination]
        else { throw Abort(.conflict, reason: "Handoff expired or changed. Review placement and replace the uplink.") }
        guard target.nat64Ready == true, target.canCarryTraffic(at: site), request.handoffVerified == true else {
            throw Abort(.conflict, reason: "Waiting for destination NAT64 readiness and operator verification.")
        }
        if phase == .place {
            guard plan.phase == .prepare, Set(ids) == [plan.source, destination] else {
                throw Abort(.conflict, reason: "Keep both hosts authorized during placement.")
            }
            return GatewayHandoff(
                source: plan.source, destination: destination, destinationChassis: chassis,
                controllerEpoch: epoch, phase: phase, deadline: seconds + 300)
        }
        guard plan.phase == .place, ids == [destination], !networks.isEmpty else {
            throw Abort(.conflict, reason: "Retirement requires placement and only the verified destination.")
        }
        let external = try await LogicalNetwork.query(on: db)
            .filter(\.$site.$id == site.requireID()).filter(\.$externalAccess == true).all()
        guard Set(external.compactMap(\.id)) == networks,
            external.allSatisfy({
                $0.gatewayChassis == chassis && $0.gatewayObservedGeneration == $0.generation - 1
                    && $0.observedGeneration == $0.generation - 1 && $0.failedGeneration != $0.generation - 1
            })
        else { throw Abort(.conflict, reason: "Waiting for current OVN placement on every external network.") }
        return nil
    }

    /// Set or remove the site's settings, from a validated request.
    static func update(
        _ request: UpdateSiteUplinkRequest, siteID: UUID, secrets: SecretsEncryptionService, on db: any Database
    ) async throws {
        // Same order of locks as a change of the address range.
        let advanced = try await SiteUplinkAddressService.advanceExternalNetworks(
            siteID: siteID, except: [], on: db)
        try await AdvisoryLock.acquireTransactionLock(.object(.floatingIPSiteAdmission, id: siteID), on: db)
        _ = try await db.requireSQL().raw("SELECT id FROM sites WHERE id = \(bind: siteID) FOR UPDATE").first()
        guard let site = try await Site.find(siteID, on: db) else {
            throw Abort(.notFound, reason: "Site no longer exists")
        }
        let hosts = try await hosts(of: siteID, type: request.type, on: db)
        if let hostIDs = request.gatewayHostIds {
            let members = Set(hosts.map(\.id))
            if let stranger = hostIDs.first(where: { !members.contains($0) }) {
                throw Abort(.badRequest, reason: "Agent \(stranger) is not a member of this site")
            }
        }
        if let mode = request.nat64, mode != .off {
            let outdated = hosts.filter { $0.supportsNAT64 == false }.map(\.name)
            guard outdated.isEmpty else {
                throw Abort(.conflict, reason: "Update these agents for NAT64: \(outdated.joined(separator: ", "))")
            }
        }
        site.gatewayHandoff = try await transition(request, site: site, hosts: hosts, networks: advanced, on: db)
        site.uplinkRevision = UUID()
        if request.nat64 == .gateway {
            // Hosts that weren't asked to translate until now have yet to answer.
            let asked = hosts.filter { site.nat64 != .gateway || !isGatewayHost($0.id, at: site) }.map(\.id)
            try await db.requireSQL().raw("UPDATE agents SET nat64_ready = NULL WHERE id = ANY(\(bind: asked))").run()
        }
        site.nat64 = request.nat64
        site.nat64Prefix = request.nat64Prefix
        site.uplinkType = request.type
        site.uplinkGateway = request.gateway
        site.uplinkGateway6 = request.gateway6
        site.uplinkASNumber = request.asNumber
        site.uplinkGatewayHostIDs = request.gatewayHostIds
        site.uplinkSharedAddress = request.sharedAddress
        site.uplinkSharedAddress6 = request.sharedAddress6
        if request.type != .peered {
            site.uplinkPeerSecret = nil
        } else if site.uplinkPeerSecret == nil {
            site.uplinkPeerSecret = try secrets.encrypt(SecureToken.generate())
        }
        try assertRangeFits(site)
        try SiteUplinkPeering.assertOutside(try await addressPools(of: site, on: db), site: site)
        if let type = request.type, type.isRouted {
            let outdated = hosts.filter { $0.supported == false }.map(\.name)
            guard outdated.isEmpty else {
                throw Abort(.conflict, reason: tooOld(outdated, for: type))
            }
        }
        try SiteUplinkPeering.assertFits(site, hosts: hosts.map(\.peer))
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
        let hosts = try await hosts(of: siteID, type: site.uplinkType, on: db)
        var warnings: [String] = []
        if let plan = site.gatewayHandoff {
            let now = try await ClusterClock.read(on: db)
            if !plan.isCurrent(epoch: site.networkControllerEpoch, at: now)
                || !hosts.contains(where: { $0.id == plan.destination && $0.chassisName == plan.destinationChassis })
            {
                warnings.append("Handoff stopped. Both hosts remain authorized. Review placement and update settings.")
            }
        }
        if let type = site.uplinkType {
            let outdated = hosts.filter { $0.supported == false }.map(\.name)
            if !outdated.isEmpty {
                warnings.append(tooOld(outdated, for: type))
            }
            if type.isRouted, site.uplinkCIDR == nil {
                warnings.append(SiteUplinkAddressService.routedSiteWarning)
            }
            if !hosts.isEmpty, !hosts.contains(where: { isGatewayHost($0.id, at: site) }) {
                warnings.append(
                    "None of the chosen gateway hosts is still a member of this site. Choose others, or allow every host."
                )
            }
        }
        if site.nat64 == .gateway {
            warnings += hosts.filter { $0.hostAddresses == nil }
                .map { "Waiting for \($0.name) to report its addresses before starting NAT64." }
            warnings += hosts.filter { isGatewayHost($0.id, at: site) && $0.nat64Ready != true }
                .map { "NAT64 is not ready on \($0.name). Check Tayga and IPv4 internet access." }
        }
        if site.nat64 == .network || (site.nat64 == .gateway && site.uplinkType?.isRouted == true) {
            if site.hasIPv6Uplink != true { warnings.append("NAT64 needs an IPv6 uplink address range.") }
        }
        let shared = site.uplinkSharedAddress.flatMap(IPv4Address.init)
        let shared6 = site.uplinkSharedAddress6.flatMap(IPv6Address.init)
        var staticRoutes: [SiteUplinkResponse.StaticRoute] = []
        if let shared {
            // A host can join, or change its address, after the settings were made.
            warnings += SiteUplinkPeering.problems(hosts: hosts.map(\.peer), shared: shared, shared6: shared6)
            staticRoutes = SiteUplinkPeering.staticRoutes(
                to: try await addressPools(of: site, on: db), shared: shared, shared6: shared6)
        }
        let gateways = try await projectGateways(at: siteID, on: db)
        let agents = try await Agent.query(on: db).filter(\.$site.$id == siteID).sort(\.$name).all()
        warnings += agents.compactMap { agent in
            let uplink = agent.dependencyObservations.first { $0.id == .siteUplink }
            return uplink?.optionalReason.map { "\(agent.name) has no working uplink: \($0.message)" }
        }
        if site.uplinkType?.isRouted == true {
            warnings += agents.compactMap { agent in
                // Healthy ones are left out, because they can have a reason too,
                // such as FRR stopped where nothing needs it.
                let frr = agent.dependencyObservations.first { $0.id == .frr && $0.functionalState != .healthy }
                return frr?.optionalReason.map { "Routing on \(agent.name) needs attention: \($0.message)" }
            }
            warnings += try await SiteUplinkAddress.query(on: db)
                .filter(\.$site.$id == siteID).filter(\.$onUplinkSwitch == false).with(\.$project).all()
                .sorted { $0.project.name < $1.project.name }
                .map { row in
                    "The site doesn't announce the addresses of project \(row.project.name), because its router is "
                        + "still on an uplink switch of its own. "
                        + (row.moveError
                            ?? "The network controller moves it by itself, unless its agent is too old.")
                }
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
            asNumber: site.uplinkASNumber, gatewayHostIds: site.uplinkGatewayHostIDs,
            nat64: site.nat64 ?? .off, nat64Prefix: site.nat64Prefix,
            sharedAddress: site.uplinkSharedAddress, sharedAddress6: site.uplinkSharedAddress6,
            staticRoutes: staticRoutes,
            hosts: hosts.map {
                .init(
                    agentId: $0.id, name: $0.name, isGatewayHost: isGatewayHost($0.id, at: site),
                    isSupported: $0.supported != false && ((site.nat64 ?? .off) == .off || $0.supportsNAT64 != false),
                    canCarryTraffic: $0.canCarryTraffic(at: site),
                    address: $0.address(near: shared))
            },
            projectGateways: gateways, warnings: warnings, uplinkRevision: site.uplinkRevision,
            handoffPhase: site.gatewayHandoff?.phase, handoffDestinationId: site.gatewayHandoff?.destination,
            handoffDeadline: site.gatewayHandoff?.deadline)
    }

    /// The projects at the site whose networks reach the outside, by name.
    private static func projectGateways(
        at siteID: UUID, on db: any Database
    ) async throws -> [SiteUplinkResponse.ProjectGateway] {
        let sql = try db.requireSQL()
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
