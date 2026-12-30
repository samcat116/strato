import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// A private way to the S3 gateway for guests on networks that asked for it, also
/// on ones without external access (ADR 0024, #1683).
///
/// Each host does it for its own guests, at the address of their network's
/// resolver: the resolver answers with that address when they ask for the
/// gateway's name, and the host passes the connections on.
enum PrivateObjectStorage {
    /// What an agent that is told of `networks` has to know. Nil without a network
    /// that wants this and can have it. The site's network controller is told of all
    /// networks, and does this only for those of its own guests.
    static func desired(
        for networks: some Sequence<LogicalNetwork>, siteID: UUID, siteResolverCapable: Bool, on db: any Database
    ) async throws -> DesiredPrivateObjectStorage? {
        guard siteResolverCapable else { return nil }
        // The way there is the resolver's IPv4 address. Its answer would hide the
        // gateway's own IPv6 address from guests without IPv4.
        let excluded = try await networksWithIPv6OnlyGuests(among: networks.filter(\.privateObjectStorage), on: db)
        let wanted = try networks.filter {
            $0.privateObjectStorage && $0.subnet != nil && $0.resolverEnabled && $0.resolverIndex != nil
                && $0.$site.id == siteID
        }.map { try $0.requireID() }.filter { !excluded.contains($0) }
        guard !wanted.isEmpty,
            let gateway = try await ObjectStorageGateway.query(on: db).filter(\.$site.$id == siteID).first(),
            hasName(gateway.endpoint)
        else { return nil }
        return DesiredPrivateObjectStorage(
            endpoint: gateway.endpoint, networkIds: wanted.sorted { $0.uuidString < $1.uuidString })
    }

    /// The networks that have IPv4 but still have guests from before that.
    private static func networksWithIPv6OnlyGuests(
        among networks: [LogicalNetwork], on db: any Database
    ) async throws -> Set<UUID> {
        // Only a network created without IPv4 has a MAC address of its own. Apple
        // VMs use their host's NAT and never have a managed address.
        let ids = networks.filter { $0.subnet != nil && $0.routerMAC != nil }.compactMap(\.id)
        guard !ids.isEmpty else { return [] }
        let rows = try await db.requireSQL().raw(
            """
            SELECT nic.logical_network_id AS id FROM vm_network_interfaces nic JOIN vms ON vms.id = nic.vm_id
            WHERE vms.hypervisor_type <> \(bind: HypervisorType.appleVirtualization.protocolValue)
                AND nic.logical_network_id = ANY(\(bind: ids)) AND NOT EXISTS (
                SELECT 1 FROM vm_interface_addresses address
                WHERE address.interface_id = nic.id AND address.family = \(bind: IPFamily.ipv4.protocolValue))
            UNION
            SELECT nic.logical_network_id AS id FROM sandbox_network_interfaces nic
            WHERE nic.logical_network_id = ANY(\(bind: ids)) AND NOT EXISTS (
                SELECT 1 FROM sandbox_interface_addresses address
                WHERE address.interface_id = nic.id AND address.family = \(bind: IPFamily.ipv4.protocolValue))
            """
        ).all(decodingColumn: "id", as: UUID.self)
        return Set(rows)
    }

    /// Guests find the way by the gateway's name, so an address can't have one.
    static func hasName(_ endpoint: String) -> Bool {
        guard var host = URLComponents(string: endpoint)?.host else { return false }
        // A complete name may end with the dot of the root. Agents take it off too.
        if host.hasSuffix(".") { host.removeLast() }
        return DNSNameSyntax.isValidDomainName(host) && !IPFamily.ipv4.matches(host)
    }

    /// Everything that `warning(for:)` goes by, read once for a list of networks.
    struct Index: Sendable {
        /// By site.
        var endpoints: [UUID: String] = [:]
        /// The names of the hosts that can't do it, by site.
        var incapable: [UUID: [String]] = [:]
        var resolvers = ResolverCapability.Index(incapable: [])
        /// The networks with guests that have no IPv4 address yet.
        var withIPv6OnlyGuests: Set<UUID> = []

        /// Why guests on a network that asked for this use the gateway's normal
        /// address, or can't reach it at all. Nil when nothing is wrong.
        func warning(for network: LogicalNetwork) -> String? {
            guard network.privateObjectStorage else { return nil }
            let siteID = network.$site.id
            guard network.subnet != nil else {
                return "Private object storage needs IPv4, which this network does not have. Add an IPv4 subnet."
            }
            guard network.resolverEnabled else {
                return "Private object storage needs the network's resolver, which is off. Turn it on."
            }
            guard let endpoint = endpoints[siteID] else {
                return "The network's site has no S3 gateway yet, so there is no object storage to reach."
            }
            guard PrivateObjectStorage.hasName(endpoint) else {
                return "Private object storage needs an S3 gateway with a DNS name, and the endpoint of this site's "
                    + "is \(endpoint)."
            }
            let withholding = resolvers.incapableAgentNames(forSite: siteID)
            guard withholding.isEmpty else {
                return "Private object storage needs the network's resolver, which "
                    + "\(withholding.joined(separator: ", ")) cannot run. Install CoreDNS there and restart the agent."
            }
            guard network.id.map(withIPv6OnlyGuests.contains) != true else {
                return "Private object storage is off while guests on this network have no IPv4 address. Recreate "
                    + "the VMs and sandboxes from before the network had IPv4."
            }
            guard let old = incapable[siteID], !old.isEmpty else { return nil }
            return "Guests on \(old.joined(separator: ", ")) can't use private object storage until the agent there "
                + "is updated."
        }
    }

    static func index(for networks: [LogicalNetwork], on db: any Database) async throws -> Index {
        let sites = Array(Set(networks.filter(\.privateObjectStorage).map { $0.$site.id }))
        guard !sites.isEmpty else { return Index() }
        let capable = try await VolumeService.agents(
            offering: AgentProtocolCompatibility.privateObjectStorage, on: db)
        let agents = try await Agent.query(on: db).filter(\.$site.$id ~~ sites).all()
        let gateways = try await ObjectStorageGateway.query(on: db).filter(\.$site.$id ~~ sites).all()
        return Index(
            endpoints: Dictionary(gateways.map { ($0.$site.id, $0.endpoint) }) { first, _ in first },
            incapable: Dictionary(grouping: agents.filter { $0.id.map(capable.contains) != true }) { $0.$site.id }
                .mapValues { $0.map(\.name).sorted() },
            resolvers: try await ResolverCapability.index(on: db),
            withIPv6OnlyGuests: try await networksWithIPv6OnlyGuests(
                among: networks.filter(\.privateObjectStorage), on: db))
    }
}
