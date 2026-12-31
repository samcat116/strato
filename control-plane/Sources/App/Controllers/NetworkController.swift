import Fluent
import StratoShared
import Vapor

struct NetworkController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let networks = routes.grouped("api", "networks")

        networks.get(use: listNetworks)
        networks.post(use: createNetwork)
        networks.get(":networkId", use: getNetwork)
        networks.put(":networkId", use: updateNetwork)
        networks.delete(":networkId", use: deleteNetwork)
        networks.put(":networkId", "announcement", use: setAnnouncement)
    }

    // MARK: - List Networks

    /// List all networks the user has access to. Global networks (no project)
    /// are always included — they are the VM-create fallback everyone can use.
    /// GET /api/networks
    /// Query params: project_id (optional),
    /// limit/offset (optional) — select the page.
    @Sendable
    func listNetworks(req: Request) async throws -> PagedResponse<NetworkResponse> {
        let paging = try ListPaging.decode(from: req)
        let networks = try await visibleNetworks(req: req)
        return paging.page(networks)
    }

    /// Every network the caller may read, newest first, ready for slicing.
    func visibleNetworks(req: Request) async throws -> [NetworkResponse] {
        // The projects to narrow the row query to, or nil for no narrowing at
        // all (a system admin). Every network belongs to a project (issue
        // #765), so the scope is the whole story — there is no project-less
        // network readable outside it.
        let projectScope: [UUID]?
        var visibility: ProjectVisibility?
        if let projectId = try req.uuidQuery("project_id") {
            try await req.authorize(
                "project:read", on: IAMNode(type: .project, id: projectId), "You don't have access to this project")

            projectScope = [projectId]
        } else {
            // Narrow to the projects the caller could reach, then let the
            // evaluator decide the ones that carry rows (`ProjectVisibility`).
            let resolved = try await ProjectVisibility.resolve(on: req)
            visibility = resolved
            projectScope = resolved.candidateProjectIDs
        }

        var query = try LogicalNetwork.query(on: req.db).filter(req.metadataFilters())
        if let projectScope {
            // An empty scope reaches no project, and therefore no network.
            query = query.filter(\.$project.$id ~~ projectScope)
        }
        let networks =
            try await query
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .all()

        var visible = networks
        if let visibility {
            let readable = try await visibility.readableProjects(
                among: networks.map { $0.$project.id }, on: req)
            visible = networks.filter { readable.contains($0.$project.id) }
        }

        // Attachment counts come from one grouped count per NIC table; both
        // count, since either kind of interface pins the network against
        // rename and delete.
        let visibleIDs = visible.compactMap(\.id)
        let vmCounts = try await VMNetworkInterface.counts(
            groupedBy: \.$logicalNetwork, in: visibleIDs, on: req.db)
        let sandboxCounts = try await SandboxNetworkInterface.counts(
            groupedBy: \.$logicalNetwork, in: visibleIDs, on: req.db)
        // One more grouped read for the zone-resolution warning (STR-201), and a
        // second only when a network on this page could have one — a deployment
        // using no DNS zones pays a single count for the whole page.
        let zoneCounts = try await DNSZoneNetwork.counts(
            groupedBy: \.$logicalNetwork, in: visibleIDs, on: req.db)
        let capability =
            zoneCounts.isEmpty
            ? ResolverCapability.Index(incapable: [])
            : try await ResolverCapability.index(on: req.db)
        let uplink = try await SiteUplinkAddressService.index(for: visible, on: req.db)
        let objectStorage = try await PrivateObjectStorage.index(for: visible, on: req.db)
        return visible.map { network in
            let id = network.id
            let attached = (id.map { vmCounts[$0] ?? 0 } ?? 0) + (id.map { sandboxCounts[$0] ?? 0 } ?? 0)
            return NetworkResponse(
                from: network, attachedInterfaceCount: attached,
                zoneResolutionWarning: ResolverCapability.zoneResolutionWarning(
                    network: network,
                    attachedZoneCount: id.map { zoneCounts[$0] ?? 0 } ?? 0,
                    incapableAgentNames: capability.incapableAgentNames(forSite: network.$site.id)),
                uplink: uplink, objectStorage: objectStorage)
        }
    }

    /// Whether a site's owning scope contains a project: an org-scoped site
    /// serves every project whose root org matches; an OU-scoped site serves
    /// only projects under that OU (directly or via a descendant OU). Legacy
    /// unscoped sites serve nothing until an operator assigns them an owner.
    static func siteScopeContains(project: Project, site: Site, on db: Database) async throws -> Bool {
        guard let siteScope = site.organizationScope else { return false }
        let projectScope: OrganizationScope
        if let orgID = project.$organization.id {
            projectScope = .organization(orgID)
        } else if let ouID = project.$organizationalUnit.id {
            projectScope = .organizationalUnit(ouID)
        } else {
            return false
        }
        return try await siteScope.contains(projectScope, on: db)
    }

    // MARK: - Create Network

    /// Create a new project-scoped network
    /// POST /api/networks
    @Sendable
    func createNetwork(req: Request) async throws -> NetworkResponse {
        let request = try req.content.decodeValidated(CreateNetworkRequest.self)

        let project = try await req.authorizedProjectForCreate(
            requested: request.projectId,
            action: "network:create", resourceKind: "networks")
        let projectId = try project.requireID()

        // Trimmed and bounded by `CreateNetworkRequest.validate()`.
        let name = request.name

        // IPv4 only when asked for. Absent an explicit /64 (or an explicit
        // opt-out), every new network gets a generated unique-local /64.
        let addressing4 = try Self.validateOptionalAddressing(subnet: request.subnet, gateway: request.gateway)
        let addressing6 = try Self.resolveIPv6Addressing(
            subnet6: request.subnet6, gateway6: request.gateway6, ipv6Enabled: request.ipv6Enabled)
        guard addressing4 != nil || addressing6 != nil else {
            throw Abort(.badRequest, reason: "A network without IPv6 needs an IPv4 subnet")
        }
        let dnsServers = try Self.validatedDNS(request.dnsServers ?? [])
        try Self.validateLeaseTime(request.leaseTime)

        // Pinning to a site constrains all the network's VMs to that site's
        // agents, where the shared OVN deployment spans the switch across
        // nodes. Validated here so a typo'd id fails the create, not the
        // first VM placement — and the site's owning scope must CONTAIN the
        // network's project: sites are dedicated capacity, so an org-scoped
        // site serves its whole org while an OU-scoped site serves only that
        // OU's subtree. A bare root-org match would let a sibling OU's
        // project force its VMs onto (and realize its switch across) capacity
        // delegated to a different OU.
        let siteId = request.siteId
        do {
            guard let site = try await Site.find(siteId, on: req.db) else {
                throw Abort(.badRequest, reason: "Site \(siteId) does not exist")
            }
            guard try await Self.siteScopeContains(project: project, site: site, on: req.db) else {
                throw Abort(
                    .badRequest,
                    reason: "Site \(siteId) does not serve the network's project")
            }
            // A site whose topology nobody authors — no designated network
            // controller, or one that is offline past the grace window or came
            // back unable to author (issue #833) — reconciles nothing: the
            // switch would be created in the database and realized nowhere, and
            // the first VM on it would park forever with no API-visible symptom
            // (issue #743). An *empty* site is not refused — pre-provisioning a
            // network for capacity that hasn't been enrolled yet is legitimate,
            // and the first OVN-capable node to join becomes the controller
            // automatically. (A site with an unusable controller has a member
            // by definition, so only the unassigned case reaches that count.)
            let authority = try await SiteNetworkAuthority.resolve(
                forSite: site,
                offlineGrace: req.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
                on: req.db)
            if let refusal = SiteNetworkAuthority.refusal(
                authority, consequence: "a network pinned to it would be realized nowhere")
            {
                let members = try await Agent.query(on: req.db).filter(\.$site.$id == siteId).count()
                guard members == 0 else { throw refusal }
            }
            if addressing4 == nil { try await Self.requireIPv6OnlySupport(siteID: siteId, on: req.db) }
        }

        let network = LogicalNetwork(
            name: name,
            subnet: addressing4?.subnet,
            gateway: addressing4?.gateway,
            subnet6: addressing6?.subnet6,
            gateway6: addressing6?.gateway6,
            projectID: projectId,
            createdByID: req.actingUserID,
            dhcpEnabled: request.dhcpEnabled ?? true,
            dnsServers: dnsServers,
            domainName: try Self.validatedDomainName(request.domainName),
            leaseTime: request.leaseTime,
            externalAccess: request.externalAccess ?? true,
            metadataEnabled: request.metadataEnabled ?? true,
            resolverEnabled: request.resolverEnabled ?? true,
            privateObjectStorage: request.privateObjectStorage ?? false,
            siteID: siteId
        )
        let labels = try await req.authorizedInitialLabels(
            request.labels, in: IAMNode(type: .project, id: projectId), creatingWith: "network:create")
        network.annotations = request.annotations ?? [:]
        do {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                DatabaseTransactionRetry.resetNewModel(network)
                network.resolverIndex = nil
                let networkID = UUID()
                network.id = networkID
                network.routerMAC = addressing4 == nil ? NetworkRouterMAC.make(networkId: networkID) : nil
                // Serialize sibling overlap checks before quota and allocation locks.
                try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectId, on: db)
                try await Self.assertNoSubnetOverlap(
                    subnet: addressing4?.subnet, subnet6: addressing6?.subnet6, projectId: projectId, excluding: nil,
                    on: db)
                // Admission precedes resolver allocation: resolver addresses are
                // fleet-wide, while the quota is what stops one project from
                // draining them (STR-236).
                try await QuotaEnforcementService.reserveNetwork(for: project, on: db)
                // Inside the same transaction as the row: the allocator's
                // advisory lock is transaction-scoped, so allocating outside it
                // would release the lock before the index it chose was durable.
                if network.resolverEnabled {
                    _ = try await ResolverAddressAllocator.ensureIndex(for: network, on: db)
                }
                let acceptedAt = try await ClusterClock.read(on: db)
                network.convergenceDeadline = acceptedAt.date.addingTimeInterval(180)
                try await network.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
                if network.externalAccess {
                    try await SiteUplinkAddressService.refresh(siteID: siteId, on: db)
                }
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "A network named '\(name)' already exists")
        }

        req.logger.info(
            "Network created",
            metadata: [
                "networkId": .string(network.id!.uuidString),
                "name": .string(network.name),
                "subnet": .string(network.subnet ?? "none"),
                "subnet6": .string(network.subnet6 ?? "none"),
                "strato.project.id": .string(projectId.uuidString),
            ])

        // Nil rather than computed: a network created a moment ago has no zone
        // attached to it, so there is nothing it can be failing to resolve.
        return NetworkResponse(
            from: network, attachedInterfaceCount: 0, zoneResolutionWarning: nil,
            uplink: try await SiteUplinkAddressService.index(for: [network], on: req.db),
            objectStorage: try await PrivateObjectStorage.index(for: [network], on: req.db))
    }

    // MARK: - Get Network

    /// Get a specific network by ID
    /// GET /api/networks/:networkId
    @Sendable
    func getNetwork(req: Request) async throws -> NetworkResponse {
        let network = try await fetchNetworkWithAction(req: req, action: "network:read")
        let count = try await attachedInterfaceCount(for: network, on: req.db)
        return NetworkResponse(
            from: network, attachedInterfaceCount: count,
            zoneResolutionWarning: try await zoneResolutionWarning(for: network, on: req.db),
            uplink: try await SiteUplinkAddressService.index(for: [network], on: req.db),
            objectStorage: try await PrivateObjectStorage.index(for: [network], on: req.db))
    }

    // MARK: - Update Network

    /// Update a network. Subnet and gateway may only change while nothing has an
    /// address in the network; the name may change anytime.
    /// PUT /api/networks/:networkId
    @Sendable
    func updateNetwork(req: Request) async throws -> NetworkResponse {
        var network = try await fetchNetworkWithAction(req: req, action: "network:update")
        let request = try req.content.decodeValidated(UpdateNetworkRequest.self)

        let interfaceCount: Int

        // Renaming an in-use network is safe since issue #765: NICs, addresses
        // and the agent's OVN objects all key on the row id, so the name is a
        // display label nothing resolves through.
        //
        if let newName = request.name, newName != network.name {
            // Renaming *into* a collision is the same hazard as creating one;
            // the guard runs with the save, under the name lock. Trimmed and
            // bounded already by `UpdateNetworkRequest.validate()`.
            network.name = newName
        }

        // Track changes that alter how agents realize the network's L3, so the
        // generation is bumped (and agents accept the new desired network state).
        if let newSubnet = request.subnet, !Self.isSameNetwork(newSubnet, network.subnet) {
            // Adding IPv4 takes nothing away from the interfaces that are there.
            if network.subnet != nil {
                try await requireNoAddressesInUse(on: network, toChange: "subnet", db: req.db)
            }
            network.subnet = newSubnet
        }

        if let newGateway = request.gateway, newGateway != network.gateway {
            // The gateway is the L3 router-port address AND the denormalized
            // gateway existing NICs already carry into their guests. Changing it
            // while VMs are attached re-addresses the OVN router port but leaves
            // those guests pointing at the old gateway, breaking their L3 — so
            // reject it in use, like a subnet change (issue #342).
            if network.gateway != nil {
                try await requireNoAddressesInUse(on: network, toChange: "gateway", db: req.db)
            }
            network.gateway = newGateway
        }

        // Re-validate the resulting subnet/gateway combination as a whole.
        let addressing4 = try Self.validateOptionalAddressing(subnet: network.subnet, gateway: network.gateway)
        network.subnet = addressing4?.subnet
        network.gateway = addressing4?.gateway

        let networkID = try network.requireID()
        // Reject the contradictory shape before entering the transaction. The
        // requested IPv6 result itself is derived from the locked row below:
        // an enable/no-op must preserve a subnet or gateway committed after
        // this request's initial read.
        if request.ipv6Enabled == false {
            guard request.subnet6 == nil, request.gateway6 == nil else {
                throw Abort(.badRequest, reason: "subnet6/gateway6 cannot be combined with ipv6Enabled=false")
            }
        }

        if let externalAccess = request.externalAccess {
            // Turning egress off pulls the router's uplink, which is what
            // every floating IP on the network NATs through — the planner
            // would silently drop their dnat_and_snat rules while the API kept
            // reporting the addresses as attached (issue #344). Make the
            // dependency explicit: detach first.
            if !externalAccess && network.externalAccess {
                let attachedFloatingIPs = try await Self.attachedFloatingIPCount(
                    networkID: networkID, on: req.db)
                guard attachedFloatingIPs == 0 else {
                    throw Abort(
                        .conflict,
                        reason:
                            "Network has \(attachedFloatingIPs) attached floating IP(s); detach them before disabling external access"
                    )
                }
            }
            network.externalAccess = externalAccess
        }

        // DHCP/DNS settings — validated then applied.
        if let dhcpEnabled = request.dhcpEnabled {
            network.dhcpEnabled = dhcpEnabled
        }
        if let dnsServers = request.dnsServers {
            network.dnsServers = try Self.validatedDNS(dnsServers)
        }
        // Captured, not just applied: an explicit `domainName` in this request
        // outranks the one the primary-zone block below would derive, and the
        // two are only distinguishable here — once applied, an operator's value
        // and a derived one are the same column (STR-201).
        let domainNameExplicit = request.domainName != nil
        if let domainName = request.domainName {
            network.domainName = try Self.validatedDomainName(domainName)
        }
        if let leaseTime = request.leaseTime {
            try Self.validateLeaseTime(leaseTime)
            network.leaseTime = leaseTime
        }

        // Applied below the generation bump, deliberately: the metadata port is
        // converged level-triggered on every network reconcile (like the DHCP
        // rows), so bumping the generation here would buy nothing and would make
        // agents treat legitimately concurrent syncs as stale.
        if let metadataEnabled = request.metadataEnabled {
            network.metadataEnabled = metadataEnabled
        }
        if let resolverEnabled = request.resolverEnabled {
            network.resolverEnabled = resolverEnabled
        }
        if let privateObjectStorage = request.privateObjectStorage {
            network.privateObjectStorage = privateObjectStorage
        }
        // Allocated on the way *on* and kept on the way off, so re-enabling never
        // moves a live address — moving one would change what guests were told
        // over DHCP and strand every lease until it renewed. Deferred to the
        // save transaction below rather than done here: the allocator's advisory
        // lock is transaction-scoped, so allocating on `req.db` would release it
        // before the chosen index was durable and let two concurrent enables
        // pick the same one.
        // The zone this network's VMs register into (issue #770). Only ever a
        // zone already attached to the network — attachment is what grants
        // resolution, and registering into a zone the network cannot resolve
        // would publish names its own VMs can't look up.
        //
        // Both branches also move the search domain, which follows the primary
        // zone while the operator has not claimed it (STR-201) — see
        // `DNSZoneService.searchDomainFollowingPrimaryZone`.
        let requestedPrimaryZoneName: String?
        if request.clearPrimaryDnsZone == true {
            guard request.primaryDnsZoneId == nil else {
                throw Abort(
                    .badRequest,
                    reason: "primaryDnsZoneId cannot be combined with clearPrimaryDnsZone=true")
            }
            requestedPrimaryZoneName = nil
            network.$primaryDNSZone.id = nil
        } else if let zoneID = request.primaryDnsZoneId {
            // One answer for a missing zone and a forbidden one, and before
            // anything that names the zone: it may be another tenant's.
            guard let zone = try await DNSZone.find(zoneID, on: req.db),
                try await req.can("dns:update", on: IAMNode(type: .dnsZone, id: zoneID))
            else {
                throw Abort(
                    .forbidden,
                    reason: "DNS zone \(zoneID) does not exist, or you don't have permission to modify it")
            }
            requestedPrimaryZoneName = zone.name
            let attached = try await DNSZoneNetwork.query(on: req.db)
                .filter(\.$zone.$id == zoneID)
                .filter(\.$logicalNetwork.$id == networkID)
                .count()
            guard attached > 0 else {
                throw Abort(
                    .conflict,
                    reason: "DNS zone '\(zone.name)' is not attached to this network; attach it first")
            }
            try await DNSZoneService.assertPrimaryZoneAssignable(
                zone: zone, networkID: networkID, on: req.db)
            network.$primaryDNSZone.id = zoneID
        } else {
            requestedPrimaryZoneName = nil
        }
        let labels = try await req.authorizedLabelChange(
            request.labels, of: network, at: IAMNode(type: .network, id: networkID))

        let affected: [DesiredStateScope]
        do {
            // Everything above prepares and authorizes the requested values.
            // The row is reloaded under lock here so two updates that began
            // from the same HTTP snapshot merge onto committed state and mint
            // successive generations instead of saving one stale model over
            // the other.
            let prepared = network
            let committed = try await DatabaseTransactionRetry.run(on: req.db) {
                db -> (LogicalNetwork, Int, [DesiredStateScope]) in
                // Project admission precedes the row lock, matching create/delete
                // and quota admission.
                try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: prepared.$project.id, on: db)
                // Addresses are allocated under this lock, so nothing can take
                // one from the old subnet between the checks below and the
                // commit. It precedes the row lock because an allocation holds
                // it while its insert locks the network's row.
                if request.changesAddressing {
                    try await IPAMService.lockNetworkAllocations([networkID], on: db)
                }
                switch try await DesiredStateGenerationWriter.lockCurrent(
                    schema: LogicalNetwork.schema, id: networkID, expectedGeneration: nil, on: db)
                {
                case .applied:
                    break
                case .missing:
                    throw Abort(.notFound, reason: "Network no longer exists")
                case .superseded:
                    throw Abort(
                        .internalServerError,
                        reason: "Network generation could not be locked")
                }
                guard let current = try await LogicalNetwork.find(networkID, on: db) else {
                    throw Abort(.notFound, reason: "Network no longer exists")
                }
                let oldName = current.name
                let oldSubnet = current.subnet
                let oldGateway = current.gateway
                let oldSubnet6 = current.subnet6
                let oldGateway6 = current.gateway6
                let oldExternalAccess = current.externalAccess
                let oldDHCPEnabled = current.dhcpEnabled
                let oldDNSServersRaw = current.dnsServersRaw
                let oldDomainName = current.domainName
                let oldLeaseTime = current.leaseTime
                let oldMetadataEnabled = current.metadataEnabled
                let oldResolverEnabled = current.resolverEnabled
                let oldResolverIndex = current.resolverIndex
                let oldPrivateObjectStorage = current.privateObjectStorage
                let oldPrimaryDNSZoneID = current.$primaryDNSZone.id
                if let expected = request.expectedPrimaryDnsZoneId, expected != oldPrimaryDNSZoneID {
                    throw Abort(
                        .conflict,
                        reason: "The network's primary DNS zone has changed; reload and try again")
                }

                let currentInterfaceCount = try await attachedInterfaceCount(for: current, on: db)
                let changesSubnet = request.subnet != nil && !Self.isSameNetwork(prepared.subnet, current.subnet)
                let changesGateway = request.gateway != nil && prepared.gateway != current.gateway
                if (changesSubnet && current.subnet != nil) || (changesGateway && current.gateway != nil) {
                    try await requireNoAddressesInUse(
                        on: current, toChange: changesSubnet ? "subnet" : "gateway", db: db)
                }

                if request.name != nil { current.name = prepared.name }
                if request.subnet != nil { current.subnet = prepared.subnet }
                if request.gateway != nil { current.gateway = prepared.gateway }

                if let requestedIPv6 = try Self.requestedIPv6Addressing(
                    request: request, currentSubnet6: current.subnet6,
                    currentGateway6: current.gateway6)
                {
                    let currentV6AddressCount =
                        try await VMInterfaceAddress.query(on: db)
                        .filter(\.$logicalNetwork.$id == networkID)
                        .filter(\.$family == IPFamily.ipv6.protocolValue)
                        .count()
                        + (try await SandboxInterfaceAddress.query(on: db)
                            .filter(\.$logicalNetwork.$id == networkID)
                            .filter(\.$family == IPFamily.ipv6.protocolValue)
                            .count())
                    if requestedIPv6.subnet6 != current.subnet6 {
                        guard current.subnet6 == nil || currentV6AddressCount == 0 else {
                            throw Abort(
                                .conflict,
                                reason:
                                    "Network has \(currentV6AddressCount) allocated IPv6 address(es); changing IPv6 would invalidate them"
                            )
                        }
                    } else if requestedIPv6.gateway6 != current.gateway6 {
                        guard currentV6AddressCount == 0 else {
                            throw Abort(
                                .conflict,
                                reason:
                                    "Network has \(currentV6AddressCount) allocated IPv6 address(es); changing the IPv6 gateway would break their L3 configuration"
                            )
                        }
                    }
                    current.subnet6 = requestedIPv6.subnet6
                    current.gateway6 = requestedIPv6.gateway6
                }

                let validated = try Self.validateOptionalAddressing(
                    subnet: current.subnet, gateway: current.gateway)
                current.subnet = validated?.subnet
                current.gateway = validated?.gateway
                guard current.subnet != nil || current.subnet6 != nil else {
                    throw Abort(
                        .conflict, reason: "This network has no IPv4 subnet, so IPv6 can't be removed from it")
                }
                if let subnet6 = current.subnet6 {
                    let validated6 = try Self.validateAddressing6(
                        subnet6: subnet6, gateway6: current.gateway6)
                    current.subnet6 = validated6.subnet6
                    current.gateway6 = validated6.gateway6
                }
                if changesSubnet || current.subnet6 != oldSubnet6 {
                    try NetworkAnnouncementService.assertNotAnnounced(current, toChange: "subnets")
                    try await Self.assertNoSubnetOverlap(
                        subnet: current.subnet, subnet6: current.subnet6,
                        projectId: current.$project.id, excluding: current.id, on: db)
                }

                if let externalAccess = request.externalAccess {
                    if !externalAccess && current.externalAccess {
                        try NetworkAnnouncementService.assertNotAnnounced(current, toChange: "external access")
                        let attachedFloatingIPs = try await Self.attachedFloatingIPCount(
                            networkID: networkID, on: db)
                        guard attachedFloatingIPs == 0 else {
                            throw Abort(
                                .conflict,
                                reason:
                                    "Network has \(attachedFloatingIPs) attached floating IP(s); detach them before disabling external access"
                            )
                        }
                    }
                    current.externalAccess = externalAccess
                }

                // Not part of what agents realize, so these never advance the
                // generation.
                if let annotations = request.annotations { current.annotations = annotations }

                if request.dhcpEnabled != nil { current.dhcpEnabled = prepared.dhcpEnabled }
                if request.dnsServers != nil { current.dnsServersRaw = prepared.dnsServersRaw }
                if request.domainName != nil { current.domainName = prepared.domainName }
                if request.leaseTime != nil { current.leaseTime = prepared.leaseTime }
                if request.metadataEnabled != nil {
                    current.metadataEnabled = prepared.metadataEnabled
                }
                if request.resolverEnabled != nil {
                    current.resolverEnabled = prepared.resolverEnabled
                }
                if request.privateObjectStorage != nil {
                    current.privateObjectStorage = prepared.privateObjectStorage
                }
                // Resolver allocation precedes any DNS-zone lock below. Both
                // locks live until this transaction commits, and the global
                // advisory-lock order is resolver_index -> dns_zone.
                if current.resolverEnabled && current.resolverIndex == nil {
                    _ = try await ResolverAddressAllocator.ensureIndex(for: current, on: db)
                }
                if request.clearPrimaryDnsZone == true || request.primaryDnsZoneId != nil {
                    let outgoing =
                        domainNameExplicit
                        ? nil : try await DNSZoneService.primaryZoneName(of: current, on: db)
                    if let zoneID = request.primaryDnsZoneId {
                        // Serialize against attachment removal, then repeat the
                        // relationship-dependent checks on the transaction that
                        // commits the pointer. The request-level checks above
                        // provide authorization and good early errors only.
                        try await DNSZoneService.lockZone(zoneID, on: db)
                        guard let zone = try await DNSZone.find(zoneID, on: db) else {
                            throw Abort(.badRequest, reason: "DNS zone \(zoneID) does not exist")
                        }
                        let attached = try await DNSZoneNetwork.query(on: db)
                            .filter(\.$zone.$id == zoneID)
                            .filter(\.$logicalNetwork.$id == networkID)
                            .count()
                        guard attached > 0 else {
                            throw Abort(
                                .conflict,
                                reason: "DNS zone '\(zone.name)' is not attached to this network; attach it first")
                        }
                        try await DNSZoneService.assertPrimaryZoneAssignable(
                            zone: zone, networkID: networkID, on: db)
                    }
                    current.$primaryDNSZone.id = request.primaryDnsZoneId
                    current.domainName = Self.searchDomainAfterPrimaryZoneChange(
                        currentDomain: current.domainName, previousZoneName: outgoing,
                        nextZoneName: requestedPrimaryZoneName,
                        domainNameExplicit: domainNameExplicit)
                }

                let addressingChanged =
                    current.subnet != oldSubnet
                    || current.gateway != oldGateway
                    || current.subnet6 != oldSubnet6
                    || current.gateway6 != oldGateway6
                let dhcpChanged =
                    current.dhcpEnabled != oldDHCPEnabled
                    || current.dnsServersRaw != oldDNSServersRaw
                    || current.domainName != oldDomainName
                    || current.leaseTime != oldLeaseTime
                let localServicesChanged =
                    current.metadataEnabled != oldMetadataEnabled
                    || current.resolverEnabled != oldResolverEnabled
                    || current.resolverIndex != oldResolverIndex
                    || current.privateObjectStorage != oldPrivateObjectStorage
                let routingChanged =
                    addressingChanged
                    || current.externalAccess != oldExternalAccess
                let primaryDNSZoneChanged =
                    current.$primaryDNSZone.id != oldPrimaryDNSZoneID
                let fabricChanged =
                    routingChanged
                    || dhcpChanged
                    || localServicesChanged
                    || primaryDNSZoneChanged
                if fabricChanged {
                    switch try await DesiredStateGenerationWriter.advance(
                        schema: LogicalNetwork.schema, id: networkID,
                        expectedGeneration: Int64(current.generation), on: db)
                    {
                    case .applied(let generation):
                        current.generation = generation
                    case .missing:
                        throw Abort(.notFound, reason: "Network no longer exists")
                    case .superseded:
                        throw Abort(
                            .internalServerError,
                            reason: "Network generation did not advance")
                    }
                }
                try await current.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
                if current.externalAccess != oldExternalAccess {
                    try await SiteUplinkAddressService.refresh(siteID: current.$site.id, on: db)
                }
                var affected: [DesiredStateScope] = []
                // The site's hosts also serve its uplink and the networks
                // announced there.
                if routingChanged { affected.append(.sites([current.$site.id])) }
                if routingChanged || primaryDNSZoneChanged {
                    affected.append(.names(zones: [], networks: [networkID]))
                } else if fabricChanged || current.name != oldName {
                    affected.append(.networks([networkID]))
                }
                return (current, currentInterfaceCount, affected)
            }
            network = committed.0
            interfaceCount = committed.1
            affected = committed.2
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "A network named '\(network.name)' already exists")
        }

        // Wake the hosts for the new DHCP config: agents reprogram OVN's
        // DHCP_Options for the subnet, and running guests pick up new DNS/lease
        // on their next renew. A lost doorbell is caught by the agents'
        // unconditional refetches. Labels and annotations never reach an agent,
        // so changing only those wakes nobody.
        for scope in affected { await req.application.agentService.syncDesiredState(of: scope) }

        req.logger.info(
            "Network updated",
            metadata: [
                "networkId": .string(network.id!.uuidString),
                "name": .string(network.name),
            ])

        return NetworkResponse(
            from: network, attachedInterfaceCount: interfaceCount,
            zoneResolutionWarning: try await zoneResolutionWarning(for: network, on: req.db),
            uplink: try await SiteUplinkAddressService.index(for: [network], on: req.db),
            objectStorage: try await PrivateObjectStorage.index(for: [network], on: req.db))
    }

    // MARK: - Announcing private subnets

    /// PUT /api/networks/:networkId/announcement — whether the site announces the
    /// network's private subnets to the outside (STR-448). Idempotent.
    ///
    /// `network:announce` is apart from `network:update`, because outside clients
    /// share one routing table: announcing a range takes it from every other
    /// project at the site. That is for whoever runs the site to allow, so it is
    /// asked on the site as well. A project's admins can write roles and policies
    /// for their own project, but not for the site (#1947).
    @Sendable
    func setAnnouncement(req: Request) async throws -> NetworkResponse {
        let existing = try await fetchNetworkWithAction(req: req, action: "network:announce")
        let networkID = try existing.requireID()
        try await req.authorize(
            "network:announce", on: IAMNode(type: .site, id: existing.$site.id),
            "You don't have permission to announce networks at this network's site")
        let kind = try req.content.decode(SetNetworkAnnouncementRequest.self).type
        let (network, changed) = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await NetworkAnnouncementService.set(kind, networkID: networkID, on: db)
        }

        if changed {
            await req.application.agentService.syncDesiredState(of: .sites([existing.$site.id]))
            let event: AuditEventType = kind == nil ? .networkAnnouncementDisabled : .networkAnnouncementEnabled
            await req.audit.record(
                AuditRecord(
                    eventType: event.rawValue,
                    userID: req.actingUserID,
                    username: req.auditUsername,
                    apiKeyID: req.apiKey?.id,
                    organizationID: try? await CrossOrgBindingGate.rootOrganizationID(
                        of: IAMNode(type: .network, id: networkID), on: req.db),
                    method: req.method.rawValue,
                    path: req.url.path,
                    resourceType: "networks",
                    resourceID: networkID.uuidString,
                    action: "network:announce",
                    sourceIP: req.auditClientIP,
                    metadata: [
                        "network": network.name, "projectId": network.$project.id.uuidString,
                        "subnets": [network.subnet, network.subnet6].compactMap { $0 }.joined(separator: ", "),
                        "siteId": network.$site.id.uuidString,
                    ].merging(await req.auditActorMetadata()) { $1 }))
            req.logger.info(
                "Announcement of a network changed",
                metadata: [
                    "networkId": .string(networkID.uuidString),
                    "type": .string(kind?.rawValue ?? "none"),
                ])
        }
        return NetworkResponse(
            from: network, attachedInterfaceCount: try await attachedInterfaceCount(for: network, on: req.db),
            zoneResolutionWarning: try await zoneResolutionWarning(for: network, on: req.db),
            uplink: try await SiteUplinkAddressService.index(for: [network], on: req.db),
            objectStorage: try await PrivateObjectStorage.index(for: [network], on: req.db))
    }

    // MARK: - Delete Network

    /// Delete a network. Networks with attached VM or sandbox interfaces are
    /// rejected with 409 — and the NIC foreign key (`ON DELETE RESTRICT`)
    /// backstops the check at the database.
    /// DELETE /api/networks/:networkId
    @Sendable
    func deleteNetwork(req: Request) async throws -> HTTPStatus {
        let network = try await fetchNetworkWithAction(req: req, action: "network:delete")

        let networkID = try network.requireID()
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await QuotaEnforcementService.lockProjectNetworkMutations(
                projectID: network.$project.id, on: db)
            guard let current = try await LogicalNetwork.find(networkID, on: db) else {
                throw Abort(.notFound, reason: "Network no longer exists")
            }
            // Load balancer admission takes the same project lock. Count
            // after acquiring it so a create that commits while this request
            // waits cannot be silently cascaded by the network delete.
            let interfaceCount = try await attachedInterfaceCount(for: current, on: db)
            let loadBalancerCount = try await LoadBalancer.query(on: db)
                .filter(\.$logicalNetwork.$id == networkID)
                .count()
            guard interfaceCount == 0 else {
                throw Abort(
                    .conflict,
                    reason: "Network is in use by \(interfaceCount) interface(s); detach them first"
                )
            }
            guard loadBalancerCount == 0 else {
                throw Abort(
                    .conflict,
                    reason: "Network is in use by \(loadBalancerCount) load balancer(s); delete them first"
                )
            }
            try await current.delete(on: db)
            try await QuotaEnforcementService.release(for: current, on: db)
            // Bindings have no FK to the resources they protect, so drop
            // them with the node.
            try await RoleBindingService.revokeAll(
                nodeType: .network, nodeID: network.id!, on: db)
            if current.externalAccess {
                try await SiteUplinkAddressService.refresh(siteID: current.$site.id, on: db)
            }
        }

        req.logger.info(
            "Network deleted",
            metadata: [
                "networkId": .string(network.id!.uuidString),
                "name": .string(network.name),
            ])

        return .noContent
    }

    // MARK: - Helper Methods

    /// How many floating IPs are attached to NICs or load balancers on the
    /// network.
    ///
    /// Joined rather than intersected in Swift: the set this counts is a
    /// handful of rows, but the reduction used to load every NIC on the
    /// network and the whole `floating_ips` table to find them.
    static func attachedFloatingIPCount(networkID: UUID, on db: Database) async throws -> Int {
        let onInterfaces = try await FloatingIP.query(on: db)
            .join(parent: \.$interface)
            .filter(VMNetworkInterface.self, \.$logicalNetwork.$id == networkID)
            .count()
        let onLoadBalancers = try await FloatingIP.query(on: db)
            .join(parent: \.$loadBalancer)
            .filter(LoadBalancer.self, \.$logicalNetwork.$id == networkID)
            .count()
        return onInterfaces + onLoadBalancers
    }

    /// Whether two IPv4 subnets are the same network, however they are written.
    static func isSameNetwork(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == b }
        guard let a4 = IPv4CIDR(a), let b4 = IPv4CIDR(b) else { return a == b }
        return a4.description == b4.description
    }

    /// Whether two CIDRs overlap. For CIDRs, ranges are either disjoint or one
    /// contains the other, so masking both to the shorter prefix and comparing
    /// the network addresses detects any overlap. Family-aware: different
    /// families never overlap. Unparsable input fails closed (treated as
    /// overlapping) — every stored subnet was validated at write time, so an
    /// unparsable one is corrupt data, and declaring it disjoint would let a
    /// duplicate slide through silently.
    static func subnetsOverlap(_ a: String, _ b: String) -> Bool {
        let a4 = IPv4CIDR(a)
        let b4 = IPv4CIDR(b)
        if let a4, let b4 { return a4.overlaps(b4) }
        let a6 = IPv6CIDR(a)
        let b6 = IPv6CIDR(b)
        if let a6, let b6 { return a6.overlaps(b6) }
        if (a4 != nil || a6 != nil) && (b4 != nil || b6 != nil) { return false }
        return true
    }

    /// Rejects a subnet that overlaps another network in the same project.
    /// Project networks share one per-project logical router, so overlapping
    /// router-port `networks` would give OVN ambiguous connected routes (and
    /// exact duplicates collide on the SNAT `logical_ip`) — issue #342. Global
    /// (project-less) networks each get their own router, so they're exempt.
    /// Each family is checked against its own sibling column.
    static func assertNoSubnetOverlap(
        subnet: String?, subnet6: String? = nil, projectId: UUID?, excluding networkId: UUID?,
        on db: any Database
    ) async throws {
        guard let projectId else { return }
        var query = LogicalNetwork.query(on: db).filter(\.$project.$id == projectId)
        if let networkId {
            query = query.filter(\.$id != networkId)
        }
        let siblings = try await query.all()
        if let subnet,
            let clash = siblings.first(where: { sibling in
                sibling.subnet.map { subnetsOverlap($0, subnet) } ?? false
            })
        {
            throw Abort(
                .conflict,
                reason:
                    "Subnet \(subnet) overlaps network '\(clash.name)' (\(clash.subnet ?? "")) in the same project; networks sharing a project share one router and must use disjoint subnets"
            )
        }
        if let subnet6,
            let clash = siblings.first(where: { sibling in
                sibling.subnet6.map { subnetsOverlap($0, subnet6) } ?? false
            })
        {
            throw Abort(
                .conflict,
                reason:
                    "IPv6 subnet \(subnet6) overlaps network '\(clash.name)' (\(clash.subnet6 ?? "")) in the same project; networks sharing a project share one router and must use disjoint subnets"
            )
        }
    }

    /// `validateAddressing` for a network that may have no IPv4.
    static func validateOptionalAddressing(
        subnet: String?, gateway: String?
    ) throws -> (subnet: String, gateway: String)? {
        guard let subnet else {
            guard gateway?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty == nil else {
                throw Abort(.badRequest, reason: "gateway requires an IPv4 subnet")
            }
            return nil
        }
        return try validateAddressing(subnet: subnet, gateway: gateway)
    }

    /// Refuses a network without IPv4 at a site with an agent that wouldn't give
    /// it a router. Every host counts, because each sets up its own guests.
    static func requireIPv6OnlySupport(siteID: UUID, on db: any Database) async throws {
        let outdated = try await IPv6OnlyNetworkSupport.outdatedHosts(at: siteID, on: db)
        guard outdated.isEmpty else {
            throw Abort(
                .conflict,
                reason: IPv6OnlyNetworkSupport.reason(
                    outdated.map(\.name), consequence: "Update the agent, or add an IPv4 subnet"))
        }
    }

    /// Validates a subnet/gateway pair, defaulting a missing gateway to the
    /// subnet's first host address.
    static func validateAddressing(subnet: String, gateway: String?) throws -> (subnet: String, gateway: String) {
        let trimmedSubnet = subnet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cidr = IPv4CIDR(trimmedSubnet), IPAMService.allocatablePrefixRange.contains(cidr.prefix) else {
            throw Abort(
                .badRequest,
                reason:
                    "Invalid subnet '\(subnet)': must be CIDR notation with a prefix between /8 and /30"
            )
        }

        let networkAddress = cidr.networkAddress.raw

        let resolvedGateway: String
        if let gateway, !gateway.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmedGateway = gateway.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let gatewayValue = IPAMService.parseIPv4(trimmedGateway) else {
                throw Abort(.badRequest, reason: "Invalid gateway address '\(gateway)'")
            }
            let broadcastAddress = networkAddress | ~cidr.mask
            guard gatewayValue > networkAddress, gatewayValue < broadcastAddress else {
                throw Abort(
                    .badRequest,
                    reason: "Gateway '\(trimmedGateway)' is not a host address inside subnet '\(trimmedSubnet)'"
                )
            }
            resolvedGateway = trimmedGateway
        } else {
            resolvedGateway = cidr.firstHost.description
        }

        // Stored without host bits: `10.0.0.5/24` names the network 10.0.0.0/24.
        return (cidr.description, resolvedGateway)
    }

    /// Resolves a create request's IPv6 addressing: an explicit /64, a
    /// generated ULA when nothing was specified (the default), or
    /// nil for an explicit `ipv6Enabled: false` opt-out.
    static func resolveIPv6Addressing(
        subnet6: String?, gateway6: String?, ipv6Enabled: Bool?
    ) throws -> (subnet6: String, gateway6: String)? {
        let trimmedSubnet6 = subnet6?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if ipv6Enabled == false {
            guard trimmedSubnet6 == nil, gateway6?.nilIfEmpty == nil else {
                throw Abort(.badRequest, reason: "subnet6/gateway6 cannot be combined with ipv6Enabled=false")
            }
            return nil
        }
        if let trimmedSubnet6 {
            let requested = try validateAddressing6(subnet6: trimmedSubnet6, gateway6: gateway6)
            try assertNotReservedForNAT64(requested.subnet6)
            return requested
        }
        guard gateway6?.nilIfEmpty == nil else {
            throw Abort(.badRequest, reason: "gateway6 requires an explicit subnet6")
        }
        let generated = IPv6Address.makeULASubnet64()
        return (generated.description, generated.firstHost.description)
    }

    private static let nat64Prefixes = ["64:ff9b::/96", "64:ff9b:1::/48"].compactMap(IPv6CIDR.init)

    /// Addresses in these ranges stand for IPv4 ones (RFC 6052, RFC 8215), also
    /// in the answers of DNS64 servers outside. Only for a new choice of subnet:
    /// a network that already has such a one must stay editable.
    static func assertNotReservedForNAT64(_ subnet6: String) throws {
        guard let cidr = IPv6CIDR(subnet6), nat64Prefixes.contains(where: { $0.overlaps(cidr) }) else { return }
        throw Abort(
            .badRequest,
            reason: "IPv6 subnet '\(subnet6)' overlaps a range that is reserved for NAT64; choose a different "
                + "prefix, or omit subnet6 to have one generated")
    }

    /// Validates an IPv6 subnet/gateway pair, canonicalizing both (the
    /// database compares addresses as strings, so exactly one spelling may
    /// exist) and defaulting a missing gateway to the subnet's first host.
    /// Only /64 tenant prefixes are accepted: wider or narrower buys nothing
    /// today and would complicate SLAAC/EUI-64 compatibility forever.
    static func validateAddressing6(
        subnet6: String, gateway6: String?
    ) throws -> (subnet6: String, gateway6: String) {
        let trimmed = subnet6.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cidr = IPv6CIDR(trimmed), cidr.prefix == 64 else {
            throw Abort(
                .badRequest,
                reason: "Invalid IPv6 subnet '\(subnet6)': must be CIDR notation with a /64 prefix")
        }
        let base = cidr.networkAddress
        guard !base.isMulticast, !base.isLinkLocal, !base.isLoopback, !base.isUnspecified else {
            throw Abort(
                .badRequest,
                reason: "Invalid IPv6 subnet '\(subnet6)': multicast, link-local, loopback, and "
                    + "unspecified prefixes are not routable tenant networks")
        }
        // The v4 metadata address is link-local and can never collide with a
        // tenant subnet; its v6 counterpart is a ULA drawn from the same space
        // tenant subnets are (STR-186). A network overlapping it would publish
        // the service localport inside its own address space and — worse —
        // inherit the metadata and resolver security-group carve-outs, which
        // sit above every rule-derived ACL, as non-overridable allows to a
        // *tenant* address. Reject the whole documented `/32` rather than the
        // containing /64: it is how the space is described everywhere else,
        // and it covers the per-network resolvers as well.
        if NetworkResolverEndpoint.v6SpaceCIDR.overlaps(cidr) {
            throw Abort(
                .badRequest,
                reason: "IPv6 subnet '\(trimmed)' overlaps \(NetworkResolverEndpoint.v6Space), which is "
                    + "reserved for Strato's own link-local services (instance metadata at "
                    + "\(InstanceMetadataEndpoint.addressV6) and the per-network DNS resolvers); "
                    + "choose a different ULA prefix, or omit subnet6 to have one generated")
        }

        let resolvedGateway: IPv6Address
        if let gateway6, let trimmedGateway = gateway6.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            guard let parsed = IPv6Address(trimmedGateway) else {
                throw Abort(.badRequest, reason: "Invalid IPv6 gateway address '\(gateway6)'")
            }
            guard cidr.contains(parsed), parsed != base else {
                throw Abort(
                    .badRequest,
                    reason: "IPv6 gateway '\(trimmedGateway)' is not a host address inside subnet '\(trimmed)'")
            }
            resolvedGateway = parsed
        } else {
            resolvedGateway = cidr.firstHost
        }

        return (cidr.description, resolvedGateway.description)
    }

    /// Derives an IPv6 edit from the row held under lock, not from the model
    /// loaded before the transaction. In particular, `ipv6Enabled: true` is a
    /// no-op for an already-enabled network and must preserve an IPv6 pair that
    /// a concurrent request committed while this request was waiting.
    static func requestedIPv6Addressing(
        request: UpdateNetworkRequest, currentSubnet6: String?, currentGateway6: String?
    ) throws -> (subnet6: String?, gateway6: String?)? {
        guard request.ipv6Enabled != nil || request.subnet6 != nil || request.gateway6 != nil else {
            return nil
        }
        if request.ipv6Enabled == false {
            guard request.subnet6 == nil, request.gateway6 == nil else {
                throw Abort(.badRequest, reason: "subnet6/gateway6 cannot be combined with ipv6Enabled=false")
            }
            return (nil, nil)
        }
        if let requestedSubnet6 = request.subnet6 {
            let requested = try validateAddressing6(
                subnet6: requestedSubnet6, gateway6: request.gateway6)
            if requested.subnet6 != currentSubnet6 { try assertNotReservedForNAT64(requested.subnet6) }
            return (requested.subnet6, requested.gateway6)
        }
        if let currentSubnet6 {
            let requested = try validateAddressing6(
                subnet6: currentSubnet6, gateway6: request.gateway6 ?? currentGateway6)
            return (requested.subnet6, requested.gateway6)
        }

        guard request.gateway6 == nil else {
            throw Abort(.badRequest, reason: "gateway6 requires subnet6 (or an existing IPv6 subnet)")
        }
        let generated = IPv6Address.makeULASubnet64()
        return (generated.description, generated.firstHost.description)
    }

    /// Validates a list of DNS resolver addresses, dropping blanks. Either
    /// family is accepted (the list stays mixed on the wire; the agent splits
    /// it when programming DHCPv4 vs DHCPv6). IPv6 entries are canonicalized.
    static func validatedDNS(_ servers: [String]) throws -> [String] {
        var cleaned: [String] = []
        for server in servers {
            let trimmed = server.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if IPAMService.parseIPv4(trimmed) != nil {
                cleaned.append(trimmed)
            } else if let canonical = IPv6Address.canonicalize(trimmed) {
                cleaned.append(canonical)
            } else {
                throw Abort(.badRequest, reason: "DNS server is not an IP address: '\(server)'")
            }
        }
        return cleaned
    }

    /// Validates the network's DHCP search domain. Absent or blank clears it;
    /// anything else must be a sequence of RFC 1123 labels.
    ///
    /// Held to a real grammar rather than trimmed free text (issue #876)
    /// because the value is not carried as a string anywhere it lands: the
    /// agent interpolates it into the guest's netplan `network-config` and into
    /// OVN's DHCP option map, where a newline authors netplan *keys* and a
    /// quote ends an OVN option early. That makes an unvalidated domain a
    /// structural edit to a file the VM configures itself from — a `routes:`
    /// block smuggled through this field would give every statically addressed
    /// NIC on the network an attacker-chosen default route.
    ///
    /// A single label is allowed, unlike a zone name: `internal` and `lan` are
    /// legitimate search domains, and netplan's `search` list and OVN's
    /// `domain_name` both take them. The safety property above comes from the
    /// label grammar, which a one-label name satisfies just as well.
    static func validatedDomainName(_ raw: String?) throws -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return try DNSName.normalizedZoneName(raw, field: "Domain name", minimumLabels: 1)
    }

    /// Applies primary-zone following semantics to the domain value reloaded
    /// under the network row lock. A concurrent explicit domain edit is then
    /// visible here and is not replaced by a value derived before the lock.
    static func searchDomainAfterPrimaryZoneChange(
        currentDomain: String?, previousZoneName: String?, nextZoneName: String?,
        domainNameExplicit: Bool
    ) -> String? {
        guard !domainNameExplicit else { return currentDomain }
        return DNSZoneService.searchDomainFollowingPrimaryZone(
            current: currentDomain, previousZoneName: previousZoneName,
            nextZoneName: nextZoneName)
    }

    static func validateLeaseTime(_ leaseTime: Int?) throws {
        guard let leaseTime else { return }
        guard leaseTime > 0 else {
            throw Abort(.badRequest, reason: "leaseTime must be a positive number of seconds")
        }
    }

    /// Number of interfaces attached to the network, VM and sandbox alike —
    /// the in-use check for subnet changes and delete. Both kinds count: a
    /// sandbox NIC holds an address from the same pool, so a network carrying
    /// only sandboxes is not idle.
    private func attachedInterfaceCount(for network: LogicalNetwork, on db: Database) async throws -> Int {
        let networkID = try network.requireID()
        let vmInterfaces = try await VMNetworkInterface.query(on: db)
            .filter(\.$logicalNetwork.$id == networkID)
            .count()
        let sandboxInterfaces = try await SandboxNetworkInterface.query(on: db)
            .filter(\.$logicalNetwork.$id == networkID)
            .count()
        return vmInterfaces + sandboxInterfaces
    }

    /// Refuses a subnet or gateway change while anything holds an address from
    /// the subnet: the interfaces, and load balancers, whose virtual IP comes
    /// from the same pool.
    private func requireNoAddressesInUse(
        on network: LogicalNetwork, toChange field: String, db: any Database
    ) async throws {
        let interfaces = try await attachedInterfaceCount(for: network, on: db)
        let loadBalancers = try await LoadBalancer.query(on: db)
            .filter(\.$logicalNetwork.$id == network.requireID())
            .count()
        guard interfaces + loadBalancers > 0 else { return }
        throw Abort(
            .conflict,
            reason:
                "Network is in use by \(interfaces) interface(s) and \(loadBalancers) load balancer(s); changing the \(field) would break their network configuration"
        )
    }

    /// The zone-resolution warning for one network (STR-201), for the handlers
    /// that answer with a single row.
    ///
    /// The zone count is asked first and short-circuits everything else: a
    /// network with no attached zone cannot be failing to deliver one, and that
    /// is the overwhelming majority of networks, so the capability read is only
    /// paid for by the ones the answer could be about.
    private func zoneResolutionWarning(for network: LogicalNetwork, on db: any Database) async throws
        -> String?
    {
        let networkID = try network.requireID()
        let zoneCount = try await DNSZoneNetwork.query(on: db)
            .filter(\.$logicalNetwork.$id == networkID)
            .count()
        guard zoneCount > 0 else { return nil }
        let capability = try await ResolverCapability.index(on: db)
        return ResolverCapability.zoneResolutionWarning(
            network: network, attachedZoneCount: zoneCount,
            incapableAgentNames: capability.incapableAgentNames(forSite: network.$site.id))
    }

    /// Fetch a network and check a canonical action. Access derives entirely from the
    /// owning project: every network has one (issue #765), so the evaluator
    /// resolves the network's parent scope and the bindings there decide.
    private func fetchNetworkWithAction(req: Request, action: String) async throws
        -> LogicalNetwork
    {
        guard let networkIdString = req.parameters.get("networkId"),
            let networkId = UUID(uuidString: networkIdString)
        else {
            throw Abort(.badRequest, reason: "Invalid network ID")
        }

        return try await req.authorizedResource(
            networkId, as: LogicalNetwork.self, nodeType: .network, action: action,
            notFoundReason: "Network not found")
    }

}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
