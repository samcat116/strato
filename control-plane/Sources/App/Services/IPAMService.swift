import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Control-plane IP address management: allocates static NIC addresses from a
/// `LogicalNetwork`'s subnet. The control plane is the IPAM owner (issue #212) —
/// agents receive allocations through the VM spec and never invent addresses.
///
/// Allocation strategy: lowest free host address, skipping the network address,
/// broadcast address, and gateway, with existing `VMNetworkInterface` rows on
/// the same network as the used set. Callers should run inside the same
/// transaction that saves the interface row; a per-network advisory lock
/// serializes concurrent allocations (VM and sandbox rows live in different
/// tables, so no unique index can span them), and each table's unique
/// `(network, address)` index backstops same-table races.
enum IPAMService {
    struct Allocation: Equatable {
        let ipAddress: String
        let netmask: String
        let prefixLength: Int
        /// The gateway of the network at the time of the allocation.
        let gateway: String?
    }

    struct Allocation6: Equatable {
        /// Canonical (RFC 5952) address text.
        let ipAddress: String
        let prefixLength: Int
        /// The gateway of the network at the time of the allocation.
        let gateway: String?
    }

    enum IPAMError: Error, LocalizedError, Equatable {
        case invalidSubnet(String)
        case invalidGateway(String)
        case poolExhausted(network: String, subnet: String)
        case networkGone(String)
        case mtuTooSmall(network: String)

        var errorDescription: String? {
            switch self {
            case .invalidSubnet(let subnet):
                return "Logical network has an invalid subnet: \(subnet)"
            case .invalidGateway(let gateway):
                return "Logical network has an invalid gateway: \(gateway)"
            case .poolExhausted(let network, let subnet):
                return "No free IP addresses left in network \(network) (\(subnet))"
            case .networkGone(let network):
                return "Network \(network) no longer exists"
            case .mtuTooSmall(let network):
                return "Network \(network) has IPv6 now, which needs an interface MTU of at least 1280"
            }
        }

        /// Low-cardinality label for the allocation-failure metric.
        var metricReason: String {
            switch self {
            case .invalidSubnet: return "invalid_subnet"
            case .invalidGateway: return "invalid_gateway"
            case .poolExhausted: return "pool_exhausted"
            case .networkGone: return "network_gone"
            case .mtuTooSmall: return "mtu_too_small"
            }
        }
    }

    /// Prefix lengths a network may allocate from. /31 and /32 have no host
    /// range; anything wider than /8 is no legitimate deployment and would make
    /// the exhaustion scan unreasonably large.
    static let allocatablePrefixRange = 8...30

    /// Takes a transaction-scoped advisory lock on the network so concurrent
    /// allocations serialize their read-allocate-insert cycle. The per-table
    /// `(logical_network_id, address)` unique indexes only catch same-table
    /// races: a concurrent VM create and sandbox create insert into different
    /// tables, so neither hits a constraint and both could commit the same
    /// address. With the lock, the second allocator waits until the first
    /// transaction commits and then reads a used set that includes the winner's
    /// row.
    ///
    /// Keyed on the network's id, not its name: names are unique only within a
    /// project (issue #765), so a name-keyed lock would merge two tenants'
    /// pools into one lock and serialize unrelated allocations.
    ///
    /// PostgreSQL-only: `pg_advisory_xact_lock` is held until the enclosing
    /// transaction ends, giving cross-replica serialization (see
    /// `QuotaEnforcementService.lockQuotas` for the same pattern). Unsupported
    /// database dialects fail rather than silently skipping the invariant.
    static func lockNetworkAllocations(
        _ networkIDs: some Sequence<UUID>,
        on db: any Database
    ) async throws {
        try await AdvisoryLock.acquireTransactionLocks(.ipam, objectIDs: networkIDs, on: db)
    }

    /// Takes the network's allocation lock and reads the network again. The
    /// caller resolved it earlier, and its subnet can have changed until the
    /// lock was granted: a network with no address in use may be readdressed.
    private static func lockAndReload(_ network: LogicalNetwork, on db: any Database) async throws -> LogicalNetwork {
        let networkID = try network.requireID()
        try await AdvisoryLock.acquireTransactionLock(.object(.ipam, id: networkID), on: db)
        guard let current = try await LogicalNetwork.find(networkID, on: db) else {
            throw IPAMError.networkGone(network.name)
        }
        return current
    }

    /// Keyed on the id because pool names are unique only within their owning
    /// org or folder (STR-105).
    static func lockFloatingIPPoolAllocation(
        _ poolID: UUID,
        on db: any Database
    ) async throws {
        try await AdvisoryLock.acquireTransactionLock(
            .object(.floatingIPPool, id: poolID), on: db)
    }

    /// The addresses `query` selects, in one array rather than one row each. An
    /// allocation holds the network's lock while it reads them, and a network
    /// can have thousands, so building a model for every one makes all other
    /// allocations on the network wait.
    private static func usedAddresses(_ query: SQLQueryString, on db: any Database) async throws -> [String] {
        let row = try await db.requireSQL().raw(
            "SELECT array_agg(used.address) AS addresses FROM (\(query)) AS used (address)"
        ).first()
        // The aggregate over no rows is NULL.
        return try row?.decode(column: "addresses", as: [String]?.self) ?? []
    }

    /// Allocates the lowest free host address in `network`'s IPv4 subnet, or nil
    /// when the network has only IPv6.
    static func allocateIP(for network: LogicalNetwork, on db: Database) async throws -> Allocation? {
        // The used set is the union of VM and sandbox addresses on the network
        // (issue #416): both draw from the same subnet, so an allocation must
        // see the other's addresses or two workloads could get the same IP.
        // Each table's own `(logical_network_id, address)` unique index
        // backstops concurrent same-table creates; cross-table (VM vs sandbox)
        // races are serialized by the advisory lock, which no unique index
        // covers.
        let network = try await lockAndReload(network, on: db)
        guard let subnet = network.subnet else { return nil }
        let networkID = try network.requireID()
        // Load-balancer VIPs are first-class allocations from this same
        // subnet (STR-28). They participate under the same advisory lock so a
        // VM, sandbox and load balancer created concurrently cannot receive
        // the same address even though they live in three tables.
        let used = Set(
            try await usedAddresses(
                """
                SELECT address FROM vm_interface_addresses
                WHERE logical_network_id = \(bind: networkID) AND family = \(bind: IPFamily.ipv4.protocolValue)
                UNION ALL
                SELECT address FROM sandbox_interface_addresses
                WHERE logical_network_id = \(bind: networkID) AND family = \(bind: IPFamily.ipv4.protocolValue)
                UNION ALL
                SELECT vip FROM load_balancers WHERE logical_network_id = \(bind: networkID)
                """, on: db
            ).compactMap(parseIPv4))

        do {
            let allocation = try allocateIP(
                networkName: network.name,
                subnet: subnet,
                gateway: network.gateway,
                used: used
            )
            Telemetry.ipamAllocated(family: "ipv4")
            return allocation
        } catch let error as IPAMError {
            Telemetry.ipamAllocationFailed(family: "ipv4", reason: error.metricReason)
            throw error
        }
    }

    /// Pure allocation core, separated for testability.
    static func allocateIP(
        networkName: String, subnet: String, gateway: String?, used: Set<UInt32>
    ) throws -> Allocation {
        guard let cidr = IPv4CIDR(subnet), allocatablePrefixRange.contains(cidr.prefix) else {
            throw IPAMError.invalidSubnet(subnet)
        }

        let broadcastAddress = cidr.networkAddress.raw | ~cidr.mask

        // A malformed gateway must fail loudly: silently treating it as absent
        // would hand the gateway's real address out to a VM.
        let gatewayValue: UInt32?
        if let gateway {
            guard let parsed = parseIPv4(gateway) else {
                throw IPAMError.invalidGateway(gateway)
            }
            gatewayValue = parsed
        } else {
            gatewayValue = nil
        }

        for candidate in cidr.firstHost.raw..<broadcastAddress {
            if candidate == gatewayValue { continue }
            if used.contains(candidate) { continue }
            return Allocation(
                ipAddress: formatIPv4(candidate), netmask: cidr.netmask.description, prefixLength: cidr.prefix,
                gateway: gateway)
        }

        throw IPAMError.poolExhausted(network: networkName, subnet: subnet)
    }

    /// Allocates the next IPv6 address in `network`'s /64, or nil when the
    /// network is v4-only. The caller checked `mtu` against the network it had
    /// read, which may not have had IPv6 yet.
    static func allocateIPv6(
        for network: LogicalNetwork, mtu: Int? = nil, on db: Database
    ) async throws -> Allocation6? {
        // Union of VM and sandbox interface IDs on the network (issue #416),
        // for the same reason as the v4 path, under the same advisory lock.
        let network = try await lockAndReload(network, on: db)
        guard let subnet6 = network.subnet6 else { return nil }
        if let mtu, mtu < 1_280 { throw IPAMError.mtuTooSmall(network: network.name) }
        let networkID = try network.requireID()
        let used = Set(
            try await usedAddresses(
                """
                SELECT address FROM vm_interface_addresses
                WHERE logical_network_id = \(bind: networkID) AND family = \(bind: IPFamily.ipv6.protocolValue)
                UNION ALL
                SELECT address FROM sandbox_interface_addresses
                WHERE logical_network_id = \(bind: networkID) AND family = \(bind: IPFamily.ipv6.protocolValue)
                """, on: db
            ).compactMap { IPv6Address($0)?.lo })

        do {
            let allocation = try allocateIPv6(
                networkName: network.name,
                subnet6: subnet6,
                gateway6: network.gateway6,
                usedInterfaceIDs: used
            )
            Telemetry.ipamAllocated(family: "ipv6")
            return allocation
        } catch let error as IPAMError {
            Telemetry.ipamAllocationFailed(family: "ipv6", reason: error.metricReason)
            throw error
        }
    }

    /// Pure IPv6 allocation core. A /64 has 2^64 hosts, so the v4 lowest-free
    /// linear scan cannot work; instead interface IDs are handed out
    /// sequentially past the highest one in use, starting at ::100 (keeping
    /// addresses short and recognizably control-plane-assigned). The database's
    /// unique (network, address) index is the backstop against concurrent
    /// creates — callers retry the enclosing transaction on a collision.
    static func allocateIPv6(
        networkName: String, subnet6: String, gateway6: String?, usedInterfaceIDs: Set<UInt64>
    ) throws -> Allocation6 {
        guard let cidr = IPv6CIDR(subnet6), cidr.prefix == 64 else {
            throw IPAMError.invalidSubnet(subnet6)
        }
        let base = cidr.networkAddress

        // Same rule as v4: a malformed gateway must fail loudly, or its real
        // address could be handed out to a VM.
        let gatewayID: UInt64?
        if let gateway6 {
            guard let parsed = IPv6Address(gateway6), cidr.contains(parsed) else {
                throw IPAMError.invalidGateway(gateway6)
            }
            gatewayID = parsed.lo
        } else {
            gatewayID = nil
        }

        var candidate = Swift.max(usedInterfaceIDs.max() ?? 0, 0xff)
        repeat {
            let (next, overflow) = candidate.addingReportingOverflow(1)
            guard !overflow else {
                // Unreachable in practice (2^64 interface IDs), but wraparound
                // must not mint the network address.
                throw IPAMError.poolExhausted(network: networkName, subnet: subnet6)
            }
            candidate = next
        } while candidate == gatewayID || usedInterfaceIDs.contains(candidate)

        return Allocation6(
            ipAddress: base.replacingInterfaceID(candidate).description, prefixLength: cidr.prefix, gateway: gateway6)
    }

    /// Allocates the lowest free floating address in `pool`'s CIDR (issue
    /// #344). Same shape as NIC allocation: the used set is the pool's
    /// existing `FloatingIP` rows, a per-pool advisory lock serializes
    /// concurrent allocations, and the `(pool_id, address)` unique index
    /// backstops same-table races. Callers run inside the transaction that
    /// saves the new row.
    static func allocateFloatingIP(for pool: FloatingIPPool, on db: Database) async throws -> String {
        let poolID = try pool.requireID()
        try await lockFloatingIPPoolAllocation(poolID, on: db)
        // The pool may have moved to another site since the caller read it. It
        // cannot move again while this holds the allocation lock.
        guard let pool = try await FloatingIPPool.find(poolID, on: db) else {
            throw Abort(.notFound, reason: "Floating IP pool no longer exists")
        }
        let used = try await usedAddresses(
            "SELECT address FROM floating_ips WHERE pool_id = \(bind: poolID)", on: db
        ).compactMap(parseIPv4)
        // The site's uplink range may lie inside the pool, and belongs to the
        // project routers. Its gateway may too.
        try await AdvisoryLock.acquireTransactionLock(
            .object(.floatingIPSiteAdmission, id: pool.$site.id), on: db)
        let site = try await Site.find(pool.$site.id, on: db)
        let uplinkRange = site?.uplinkCIDR.flatMap(IPv4CIDR.init)
            .map { $0.networkAddress.raw...($0.networkAddress.raw | ~$0.mask) }
        return try allocateIP(
            networkName: pool.name,
            subnet: pool.cidr,
            gateway: pool.gateway,
            used: Set(used).union(uplinkRange.map(Set.init) ?? []).union([site?.gatewayAddress?.raw].compactMap { $0 })
        ).ipAddress
    }

    // MARK: - IPv4 helpers

    // Thin wrappers over the StratoShared address types, kept for the many
    // existing call sites.

    static func parseIPv4(_ string: String) -> UInt32? {
        IPv4Address(string)?.raw
    }

    static func formatIPv4(_ value: UInt32) -> String {
        IPv4Address(raw: value).description
    }
}

/// Each case is about the network's current state, not about a fault here.
extension IPAMService.IPAMError: AbortError {
    var status: HTTPResponseStatus { .conflict }
    var reason: String { errorDescription ?? "No address could be allocated" }
}
