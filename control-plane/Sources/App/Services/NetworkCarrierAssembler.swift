import Fluent
import Foundation
import Metrics
import SQLKit
import StratoShared
import Vapor

extension DesiredStateAssembler {
    /// The DNS zones this sync's topology authority should realize (STR-39):
    /// every zone attached to a network whose topology the receiving agent
    /// authors, with the zone's full effective contents.
    ///
    /// **The records are assembled fleet-wide, not from the receiving agent's
    /// own VMs.** That is the load-bearing difference between this and every
    /// other list in the sync. A zone's names span every VM on every network
    /// that registers into it — a VM created on agent A changes a zone realized
    /// by agent B — and `DNSZoneAssembler` reads those rows directly rather
    /// than from anything scoped to `agentId`. What the scope decides here is
    /// only *which zones* this agent is responsible for, never whose records
    /// they contain.
    ///
    /// A consequence worth naming: a zone attached to networks in two sites is
    /// realized identically in both, so site A answers for site B's VMs. That
    /// is DNS behaving as DNS — a name resolving is not a claim that the
    /// address is reachable — and the alternative (per-site subsets of one
    /// zone) would make a zone's contents depend on where you asked, which is
    /// what split-horizon views exist to express deliberately.
    func desiredDNSZones(networkIDs: Set<UUID>, on db: any Database) async throws
        -> [DesiredDNSZone]
    {
        guard !networkIDs.isEmpty else { return [] }
        let attachments = try await DNSZoneNetwork.query(on: db)
            .filter(\.$logicalNetwork.$id ~~ Array(networkIDs))
            .all()
        guard !attachments.isEmpty else { return [] }

        var networksByZone: [UUID: [UUID]] = [:]
        for attachment in attachments {
            networksByZone[attachment.$zone.id, default: []].append(attachment.$logicalNetwork.id)
        }
        // Every host with a VM on one of the zone's networks asks for the whole
        // zone on every poll. Compare a fingerprint first, so that a zone is
        // built once per change and not once per poll.
        var zones: [DesiredDNSZone] = []
        for current in try await DNSZoneAssembler.fingerprints(forZones: Array(networksByZone.keys), on: db) {
            let shared = try await app.desiredDNSZoneCache.zone(current.zoneID, fingerprint: current.value) {
                try await DNSZoneAssembler.fingerprintedZone(current.zoneID, on: db)
            }
            guard var zone = shared else { continue }
            zone.networkIds.values = (networksByZone[current.zoneID] ?? []).map(\.uuidString).sorted()
            zones.append(zone)
        }
        return zones.sorted { $0.zoneID < $1.zoneID }
    }

    /// Whether every agent that could host a guest on this agent's networks can
    /// answer on the resolver address (STR-40).
    ///
    /// Deliberately a property of the **site**, not of the receiving agent. A
    /// network's resolver is advertised through one DHCP row — authored by the
    /// site's topology authority — but answered by a CoreDNS on each chassis.
    /// Ask the agent alone and a site with one un-upgraded host hands every
    /// guest on that network an address that resolves until the guest's VM is
    /// migrated, which presents as an intermittent network fault rather than as
    /// the missing dependency it is.
    ///
    /// Offline agents count, with what they last reported: see
    /// `ResolverCapability.incapableAgentNames`.
    ///
    /// An agent this assembly could not load at all is not asked — the caller
    /// sends nil rather than an opinion, because `false` here is a teardown
    /// instruction rather than silence.
    func resolverCapableSiteWide(site: Site, on db: any Database) async throws -> Bool {
        let siteID = try site.requireID()
        // The names are what makes the withholding actionable, and a few are
        // enough: in a site where no host can run the resolver, every poll of
        // every host would read them all.
        let names = try await ResolverCapability.incapableAgentNames(inSite: siteID, limit: 20, on: db)
        guard names.isEmpty else {
            app.logger.notice(
                "Withholding the per-network DNS resolver: not every agent in the site can run it",
                metadata: [
                    "siteId": .string(siteID.uuidString),
                    "incapableAgents": .string(names.joined(separator: ",")),
                    "remedy": .string(
                        "install CoreDNS on these hosts and restart their agents, "
                            + "or delete the rows of any that are decommissioned"),
                ])
            return false
        }
        // No empty-site guard: this is only ever called for an agent, and that
        // agent is in the site, so the set is never empty.
        return true
    }

    /// Load an id-indexed logical-network slice without ever issuing an
    /// unbounded table scan. Empty scopes intentionally produce no query.
    func logicalNetworks(
        ids: Set<UUID>, on db: any Database
    ) async throws -> [UUID: LogicalNetwork] {
        guard !ids.isEmpty else { return [:] }
        return Dictionary(
            uniqueKeysWithValues: try await LogicalNetwork.query(on: db)
                .filter(\.$id ~~ Array(ids))
                .all()
                .compactMap { network in network.id.map { ($0, network) } })
    }

    /// The networks, their routers' uplink addresses keyed by site and project,
    /// and the uplink settings of the agent's site.
    typealias NetworkSnapshot = (
        networks: [UUID: LogicalNetwork], uplinkAddresses: [[UUID]: SiteUplinkAddress],
        siteUplink: DesiredSiteUplink?
    )

    /// All read from one database snapshot, the site's row included.
    ///
    /// A new range or gateway moves routers and advances their networks'
    /// generations in one transaction. Separate reads could pair a new address
    /// with the old generation, or a new generation with the old gateway. Agents
    /// could not tell such a sync from a correct one.
    func networkSnapshot(ids: Set<UUID>, siteID: UUID, agentID: UUID, on db: any Database) async throws
        -> NetworkSnapshot
    {
        try await db.transaction { db in
            let sql = try db.requireSQL()
            // A read-only snapshot is never refused, so this needs no retry.
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY").run()
            let networks = try await logicalNetworks(ids: ids, on: db)
            let assigned = try await SiteUplinkAddressService.assignments(for: Array(networks.values), on: db)
            var uplink = try await SiteUplinkService.desired(
                siteID: siteID, agentID: agentID, secrets: app.secretsEncryption, on: db)
            if uplink?.hasTranslation == true {
                uplink?.translation.networks.values = networks.compactMap { id, network in
                    network.$site.id == siteID && network.externalAccess && network.subnet == nil ? id.uuidString : nil
                }.sorted()
            }
            return (
                networks,
                Dictionary(uniqueKeysWithValues: assigned.map { ([$0.$site.id, $0.$project.id], $0) }),
                uplink
            )
        }
    }

    /// The networks that `VMSpecBuilder.routedSubnets` chooses from, in one query
    /// for the whole sync. None unless a VM needs such routes.
    func internalNetworks(
        beside vms: [VM], networksByID: [UUID: LogicalNetwork], siteID: UUID, on db: any Database
    ) async throws -> [LogicalNetwork] {
        let projectIDs = Set(
            vms.flatMap { vm -> [UUID] in
                let networks = vm.networkInterfaces.compactMap { networksByID[$0.logicalNetworkID] }
                guard VMSpecBuilder.needsRoutedSubnets(networks) else { return [] }
                return networks.filter { !$0.externalAccess }.map(\.$project.id)
            })
        guard !projectIDs.isEmpty else { return [] }
        return try await LogicalNetwork.query(on: db)
            .filter(\.$project.$id ~~ Array(projectIDs))
            .filter(\.$site.$id == siteID)
            .filter(\.$externalAccess == false)
            .all()
    }

    /// The optional ACL attached to each authoritative logical network. One
    /// bounded eager load avoids a rule query per switch, and both the outer
    /// index and each rule list are made deterministic before they reach the
    /// desired-state digest.
    func desiredNetworkACLs(
        networkIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: DesiredNetworkACL] {
        guard !networkIDs.isEmpty else { return [:] }
        let rows = try await NetworkACL.query(on: db)
            .filter(\.$logicalNetwork.$id ~~ Array(networkIDs))
            .with(\.$rules)
            .all()

        var byNetwork: [UUID: DesiredNetworkACL] = [:]
        for acl in rows {
            guard let aclID = acl.id else { continue }
            let rules = acl.rules
                .compactMap { rule -> DesiredNetworkACLRule? in
                    guard let ruleID = rule.id else { return nil }
                    return DesiredNetworkACLRule(
                        id: ruleID,
                        ruleNumber: rule.ruleNumber,
                        direction: rule.direction.rawValue,
                        ethertype: rule.ethertype.rawValue,
                        action: rule.action.rawValue,
                        protocolName: rule.protocolName,
                        portRangeMin: rule.portRangeMin,
                        portRangeMax: rule.portRangeMax,
                        remoteCIDR: rule.remoteCIDR)
                }
                .sorted { lhs, rhs in
                    let lhsDirection = lhs.direction == "ingress" ? 0 : 1
                    let rhsDirection = rhs.direction == "ingress" ? 0 : 1
                    if lhsDirection != rhsDirection { return lhsDirection < rhsDirection }
                    if lhs.ruleNumber != rhs.ruleNumber { return lhs.ruleNumber < rhs.ruleNumber }
                    return lhs.id < rhs.id
                }
            byNetwork[acl.$logicalNetwork.id] = DesiredNetworkACL(
                id: aclID, generation: acl.generation, rules: rules)
        }
        return byNetwork
    }

    /// Which networks an agent's sync should carry, and whether the agent is
    /// the topology authority for the NB it writes to (issue #343).
    ///
    /// - The agent designated as the site's network controller: the whole
    ///   site shares one NB and this agent is its single topology writer, so
    ///   it gets every network referenced by any VM in the site plus every
    ///   network pinned to the site (pinned-but-unused networks are realized
    ///   ahead of their first VM).
    /// - Any other agent: non-authoritative and empty. It still binds
    ///   its own VMs' ports to the shared NB, but topology belongs to the
    ///   controller — two level-triggered writers would fight over teardown.
    func networkAssemblyScope(
        agent: Agent, site: Site, on db: any Database
    ) async throws -> NetworkAssemblyScope {
        guard let agentUUID = agent.id, site.id == agent.$site.id else {
            throw Abort(.internalServerError, reason: "Cannot assemble topology without an agent site")
        }
        let siteID = agent.$site.id

        guard let controllerID = site.$networkControllerAgent.id else {
            // No designated controller: nobody may author topology, so the
            // site's networks are realized nowhere until one is set. Loud —
            // this is a misconfiguration, not a transient.
            app.logger.warning(
                "Site has no network controller; its networks will not be reconciled",
                metadata: ["site": .string(site.name), "strato.agent.name": .string(agent.name)])
            return NetworkAssemblyScope(networkIDs: [], authoritative: false, hostIDs: [])
        }
        guard controllerID == agentUUID else {
            return NetworkAssemblyScope(networkIDs: [], authoritative: false, hostIDs: [])
        }

        let hostIDs = try await Agent.query(on: db)
            .filter(\.$site.$id == siteID)
            .all(\.$id)
            .map(\.uuidString)
        // A site can have thousands of workloads on a few networks, so the
        // database narrows them down (#2269). Sandboxes placed anywhere in the
        // site reference networks the controller must realize too (issue #416).
        struct Row: Decodable { let id: UUID }
        let networks = try await db.requireSQL().raw(
            """
            SELECT id FROM logical_networks WHERE site_id = \(bind: siteID)
            UNION SELECT n.logical_network_id FROM vm_network_interfaces n JOIN vms v ON v.id = n.vm_id
            WHERE v.hypervisor_id = ANY(\(bind: hostIDs))
            UNION SELECT n.logical_network_id FROM sandbox_network_interfaces n JOIN sandboxes s ON s.id = n.sandbox_id
            WHERE s.hypervisor_id = ANY(\(bind: hostIDs))
            """
        ).all(decoding: Row.self)
        return NetworkAssemblyScope(
            networkIDs: Set(networks.map(\.id)), authoritative: true, hostIDs: Set(hostIDs))
    }

    /// VM NIC id → attached security-group ids (sorted for stable wire output)
    /// for the given interfaces.
    func nicSecurityGroupMemberships(
        interfaceIDs: [UUID], on db: any Database
    ) async throws -> [UUID: [UUID]] {
        guard !interfaceIDs.isEmpty else { return [:] }
        let memberships = try await VMInterfaceSecurityGroup.query(on: db)
            .filter(\.$interface.$id ~~ interfaceIDs)
            .all()
        var byInterface: [UUID: [UUID]] = [:]
        for membership in memberships {
            byInterface[membership.$interface.id, default: []].append(membership.$securityGroup.id)
        }
        return byInterface.mapValues { $0.sorted { $0.uuidString < $1.uuidString } }
    }

    /// The sandbox twin (STR-102), reading the sandbox NICs' own join table.
    ///
    /// Its result is discarded for an agent that does not advertise sandbox
    /// networking, since the whole `NetworkSpec` is withheld from one
    /// (STR-103). That is one `IN` query per sync per agent that hosts sandbox
    /// NICs — the `isEmpty` guard means agents without them pay nothing — and
    /// it is not worth a second condition to skip: the memberships are what
    /// make a sandbox port come up filtered rather than unmanaged, so they must
    /// be in hand the moment the capability does light up.
    ///
    /// Kept as a separate query and a separate dictionary rather than merged
    /// with the VM map: the two ids could only share a keyspace because they
    /// come from different tables and so cannot collide, which is true but
    /// unstated — and the cost of not relying on it is one local. Generalizing
    /// the two queries behind a protocol is worse still: the join models'
    /// `@Parent` fields are differently typed, so it would buy two call sites a
    /// layer of Fluent generics.
    func sandboxNICSecurityGroupMemberships(
        interfaceIDs: [UUID], on db: any Database
    ) async throws -> [UUID: [UUID]] {
        guard !interfaceIDs.isEmpty else { return [:] }
        let memberships = try await SandboxInterfaceSecurityGroup.query(on: db)
            .filter(\.$interface.$id ~~ interfaceIDs)
            .all()
        var byInterface: [UUID: [UUID]] = [:]
        for membership in memberships {
            byInterface[membership.$interface.id, default: []].append(membership.$securityGroup.id)
        }
        return byInterface.mapValues { $0.sorted { $0.uuidString < $1.uuidString } }
    }

    /// The security groups the desired-state sync should carry for a topology
    /// authority: every group attached to a NIC of a VM *or sandbox* placed on
    /// the hosts whose topology the receiving agent authors, expanded to the
    /// transitive closure over rule references so every `$pg_…` address-set
    /// match resolves against an existing port group.
    ///
    /// The sandbox arm (STR-102) runs regardless of whether the *receiving*
    /// agent will be sent any sandbox `NetworkSpec` (STR-103). That is the
    /// point: the authority realizes a sandbox's port groups and ACLs before
    /// any sandbox port exists, so the moment a host gains the sandbox-networking
    /// capability is not also the moment those groups are first created, which
    /// would park every first sandbox create on `DependencyPendingError`. A
    /// port group with no members matches nothing, so realizing it early costs
    /// an OVN row and changes no traffic.
    func desiredSecurityGroups(
        onHosts hostIDs: Set<String>, siteID: UUID, on db: any Database
    ) async throws -> [DesiredSecurityGroup] {
        let sql = try db.requireSQL()
        let hosts = Array(hostIDs)
        struct Row: Decodable { let id: UUID }
        let projects = try await sql.raw(
            """
            SELECT project_id AS id FROM vms WHERE hypervisor_id = ANY(\(bind: hosts))
            UNION SELECT project_id FROM sandboxes WHERE hypervisor_id = ANY(\(bind: hosts))
            """
        ).all(decoding: Row.self)
        var projectIDs = Set(projects.map(\.id))
        // A project with no remaining workload in this site is absent from the
        // hosts' workloads. Its persisted scope rows are the durable
        // breadcrumb that lets this authority remove those rows instead of
        // leaving an old pending/degraded site in the group aggregate forever.
        let priorScope = try await SecurityGroupSiteObservation.query(on: db)
            .filter(\.$site.$id == siteID)
            .with(\.$securityGroup)
            .all()
        projectIDs.formUnion(priorScope.map { $0.securityGroup.$project.id })
        try await SecurityGroupSiteConvergence.reconcileScopes(projectIDs: projectIDs, on: db)

        // Both workloads, not just VMs: a site hosting sandboxes and no VM NICs
        // would otherwise silently receive no groups at all, and nothing
        // downstream would report the omission.
        let attached = try await sql.raw(
            """
            SELECT g.security_group_id AS id FROM vm_interface_security_groups g
            JOIN vm_network_interfaces n ON n.id = g.interface_id JOIN vms v ON v.id = n.vm_id
            WHERE v.hypervisor_id = ANY(\(bind: hosts))
            UNION SELECT g.security_group_id FROM sandbox_interface_security_groups g
            JOIN sandbox_network_interfaces n ON n.id = g.interface_id JOIN sandboxes s ON s.id = n.sandbox_id
            WHERE s.hypervisor_id = ANY(\(bind: hosts))
            """
        ).all(decoding: Row.self)
        var groupIDs = Set(attached.map(\.id))

        // Reference closure: rules pointing at groups outside the attached
        // set pull those groups in (definitions only — their ACLs matter for
        // the address set, and membership comes from whatever NICs attach
        // them). Bounded by the per-project group cap.
        var frontier = groupIDs
        while !frontier.isEmpty {
            let referenced = Set(
                try await SecurityGroupRule.query(on: db)
                    .filter(\.$securityGroup.$id ~~ Array(frontier))
                    .all()
                    .compactMap { $0.$remoteGroup.id })
            frontier = referenced.subtracting(groupIDs)
            groupIDs.formUnion(frontier)
        }
        guard !groupIDs.isEmpty else { return [] }

        let groups = try await SecurityGroup.query(on: db)
            .filter(\.$id ~~ Array(groupIDs))
            .with(\.$rules)
            .all()
        return
            groups
            .compactMap { group -> DesiredSecurityGroup? in
                guard let groupId = group.id else { return nil }
                let rules = group.rules.compactMap { rule -> DesiredSecurityGroupRule? in
                    guard let ruleId = rule.id else { return nil }
                    return DesiredSecurityGroupRule(
                        id: ruleId,
                        direction: rule.direction.rawValue,
                        ethertype: rule.ethertype.rawValue,
                        protocolName: rule.protocolName,
                        portRangeMin: rule.portRangeMin,
                        portRangeMax: rule.portRangeMax,
                        remoteCIDR: rule.remoteCIDR,
                        remoteGroupId: rule.$remoteGroup.id,
                        log: rule.log
                    )
                }
                .sorted { $0.id < $1.id }
                return DesiredSecurityGroup(id: groupId, generation: group.generation, rules: rules)
            }
            .sorted { $0.id < $1.id }
    }

    /// The load balancers of the given networks, by network. Every poll of a
    /// site's controller reads them all, so the number of queries must not grow
    /// with the number of load balancers (#2269).
    func desiredLoadBalancers(
        networkIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: [DesiredLoadBalancer]] {
        guard !networkIDs.isEmpty else { return [:] }
        let rows = try await LoadBalancer.query(on: db)
            .filter(\.$logicalNetwork.$id ~~ networkIDs)
            .sort(\.$id)
            .all()
        let ids = rows.compactMap(\.id)
        guard !ids.isEmpty else { return [:] }
        let listeners = Dictionary(
            grouping: try await LoadBalancerListener.query(on: db)
                .filter(\.$loadBalancer.$id ~~ ids)
                .sort(\.$port)
                .sort(\.$id)
                .all(),
            by: \.$loadBalancer.id)
        let backends = Dictionary(
            grouping: try await reachableBackends(ofLoadBalancers: ids, on: db), by: \.loadBalancerID)

        var byNetwork: [UUID: [DesiredLoadBalancer]] = [:]
        for row in rows {
            guard let loadBalancerID = row.id else { continue }
            let desired = DesiredLoadBalancer(
                id: loadBalancerID,
                name: row.name,
                vip: row.vip,
                protocolName: row.protocolName.rawValue,
                generation: row.generation,
                healthCheck: DesiredLoadBalancerHealthCheck(
                    enabled: row.healthCheckEnabled,
                    intervalSeconds: row.healthCheckIntervalSeconds,
                    timeoutSeconds: row.healthCheckTimeoutSeconds,
                    successThreshold: row.healthCheckSuccessThreshold,
                    failureThreshold: row.healthCheckFailureThreshold),
                listeners: (listeners[loadBalancerID] ?? []).compactMap { listener in
                    listener.id.map {
                        DesiredLoadBalancerListener(
                            id: $0, port: listener.port, backendPort: listener.backendPort)
                    }
                },
                backends: (backends[loadBalancerID] ?? []).map(\.desired))
            byNetwork[row.$logicalNetwork.id, default: []].append(desired)
        }
        return byNetwork
    }

    /// A NIC that is being detached leaves the desired OVN set now. Its backend
    /// goes with the NIC's row, once the agent confirms the detach.
    private func reachableBackends(
        ofLoadBalancers ids: [UUID], on db: any Database
    ) async throws -> [ReachableBackend] {
        try await db.requireSQL().raw(
            """
            SELECT b.id, b.load_balancer_id, b.address, NULL::uuid AS vm_id, NULL::bigint AS order_index,
                NULL::uuid AS network_id, NULL::text AS gateway
            FROM load_balancer_backends b
            WHERE b.load_balancer_id = ANY(\(bind: ids)) AND b.address IS NOT NULL
            UNION ALL
            SELECT b.id, b.load_balancer_id, a.address, n.vm_id, n.order_index, n.logical_network_id, w.gateway
            FROM load_balancer_backends b
            JOIN vm_network_interfaces n ON n.id = b.interface_id AND n.detach_generation IS NULL
            JOIN logical_networks w ON w.id = n.logical_network_id
            CROSS JOIN LATERAL (
                SELECT address FROM vm_interface_addresses
                WHERE interface_id = n.id AND family = \(bind: IPFamily.ipv4.protocolValue)
                LIMIT 1
            ) a
            WHERE b.load_balancer_id = ANY(\(bind: ids)) AND b.address IS NULL
            ORDER BY id
            """
        ).all(decoding: ReachableBackend.self)
    }

    /// Floating IPs (issue #344) the desired-state sync should carry, keyed by
    /// the attached NIC's network name: each becomes a `dnat_and_snat` rule on
    /// that network's router. Only attachments to VMs placed on `agentIDs` —
    /// the hosts whose topology the receiving agent authors.
    func desiredFloatingIPs(
        forAgentIDs agentIDs: Set<String>, networkIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: [DesiredFloatingIP]] {
        guard !agentIDs.isEmpty, !networkIDs.isEmpty else { return [:] }
        // Filtered in SQL: every site's controller asks for its own on every
        // poll, so reading all sites' floating IPs here would multiply them by
        // the number of sites. A NIC that is being detached gets no rule. The
        // rule uses the NIC's stable `order_index`, which is also the slot
        // encoded in its OVN logical-port name.
        let sql = try db.requireSQL()
        let attached = try await sql.raw(
            """
            SELECT f.address AS external_ip, n.logical_network_id AS network_id, n.vm_id, n.order_index,
                CASE WHEN n.detach_generation IS NULL THEN (
                    SELECT a.address FROM vm_interface_addresses a
                    WHERE a.interface_id = n.id AND a.family = \(bind: IPFamily.ipv4.protocolValue)
                    LIMIT 1
                ) END AS logical_ip
            FROM vms v
            JOIN vm_network_interfaces n ON n.vm_id = v.id
            JOIN floating_ips f ON f.interface_id = n.id
            WHERE v.hypervisor_id = ANY(\(bind: Array(agentIDs)))
            """
        ).all(decoding: AttachedFloatingIP.self)

        var byNetwork: [UUID: [DesiredFloatingIP]] = [:]
        for floatingIP in attached {
            guard let logicalIP = floatingIP.logicalIP else {
                app.logger.warning(
                    "Floating IP attached to a NIC without an IPv4 address; skipping its NAT rule",
                    metadata: ["address": .string(floatingIP.externalIP)])
                continue
            }
            byNetwork[floatingIP.networkID, default: []].append(
                DesiredFloatingIP(
                    externalIP: floatingIP.externalIP,
                    logicalIP: logicalIP,
                    vmId: floatingIP.vmID,
                    nicIndex: floatingIP.orderIndex))
        }
        let loadBalancerFloatingIPs = try await sql.raw(
            """
            SELECT f.address AS external_ip, l.logical_network_id AS network_id, l.vip
            FROM load_balancers l
            JOIN floating_ips f ON f.load_balancer_id = l.id
            WHERE l.logical_network_id = ANY(\(bind: Array(networkIDs)))
            """
        ).all(decoding: LoadBalancerFloatingIP.self)
        for floatingIP in loadBalancerFloatingIPs {
            byNetwork[floatingIP.networkID, default: []].append(
                DesiredFloatingIP(externalIP: floatingIP.externalIP, logicalIP: floatingIP.vip))
        }
        return byNetwork.mapValues { $0.sorted { $0.externalIp < $1.externalIp } }
    }
}

/// A floating IP on a VM's NIC. `logicalIP` is nil when the NIC can't take the
/// NAT rule: it has no IPv4 address, or it is being detached.
private struct AttachedFloatingIP: Decodable {
    let externalIP: String
    let networkID: UUID
    let vmID: UUID
    let orderIndex: Int
    let logicalIP: String?

    enum CodingKeys: String, CodingKey {
        case externalIP = "external_ip"
        case networkID = "network_id"
        case vmID = "vm_id"
        case orderIndex = "order_index"
        case logicalIP = "logical_ip"
    }
}

private struct ReachableBackend: Decodable {
    let id: UUID
    let loadBalancerID: UUID
    let address: String
    /// Only for a NIC.
    let vmID: UUID?
    let orderIndex: Int?
    let networkID: UUID?
    let gateway: String?

    enum CodingKeys: String, CodingKey {
        case id, address, gateway
        case loadBalancerID = "load_balancer_id"
        case vmID = "vm_id"
        case orderIndex = "order_index"
        case networkID = "network_id"
    }

    var desired: DesiredLoadBalancerBackend {
        DesiredLoadBalancerBackend(
            id: id, ipAddress: address, vmId: vmID, nicIndex: orderIndex, networkId: networkID,
            healthCheckSourceIP: gateway)
    }
}

private struct LoadBalancerFloatingIP: Decodable {
    let externalIP: String
    let networkID: UUID
    let vip: String

    enum CodingKeys: String, CodingKey {
        case externalIP = "external_ip"
        case networkID = "network_id"
        case vip
    }
}
