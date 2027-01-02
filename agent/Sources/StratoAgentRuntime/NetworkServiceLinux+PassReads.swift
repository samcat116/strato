import Foundation
import StratoAgentCore

#if os(Linux)
import SwiftOVN

/// Northbound tables that an authoritative network pass reads once.
///
/// The northbound client can fetch a whole table or one row by name, not a row by
/// its UUID or owner. A pass looks up such rows for every network, router and
/// floating IP, so fetching the table for each of them made the pass grow with the
/// square of the site.
///
/// A table kept here may be out of date: VMs start during a pass, here and on other
/// hosts, and the gateway watch moves gateways. So it only ever answers that a row
/// is there and needs no change. Anything else reads the table again and decides
/// from that. Work that runs beside the pass doesn't see these tables at all.
/// DHCP rows have no parent that tells whether one was added or changed, so they
/// are kept for a shorter time: see `convergeDHCP(for:)`.
struct NorthboundPassReads {
    /// The pass that the current task belongs to.
    @TaskLocal static var currentPass: UUID?
    let pass = UUID()

    /// By the network that owns the row.
    var dhcpOptions: [UUID: [OVNDHCPOptions]]?
    var routers: RouterIndex?
    // By UUID. A router or router port that is read by name says which rows it
    // has, so a row that is missing here was added since.
    var natRules: [String: OVNNAT]?
    var policies: [String: OVNLogicalRouterPolicy]?
    var staticRoutes: [String: OVNLogicalRouterStaticRoute]?
    var gatewayChassis: [String: OVNGatewayChassis]?

    struct RouterIndex {
        /// The UUIDs of the routers with a name.
        private(set) var uuids: [String: [String]] = [:]
        /// The names of the routers that have a port, by the port's UUID.
        private(set) var parents: [String: [String]] = [:]

        init(_ routers: [OVNLogicalRouter]) {
            for router in routers {
                uuids[router.name, default: []].append(router.uuid ?? "unknown")
                for port in Set(router.ports ?? []) { parents[port, default: []].append(router.name) }
            }
        }

        /// A router port has one intended parent. A missing, stale, or multiple one
        /// is drift, which has to be repaired before the network generation is
        /// reported as observed.
        func hasPort(_ uuid: String, onlyOn router: String) -> Bool { parents[uuid] == [router] }
    }
}

#endif

extension NetworkServiceLinux {
    /// Runs an authoritative pass whose table reads are shared.
    func withSharedPassReads<R>(_ body: () async -> R) async -> R {
        #if os(Linux)
        passReadsRevision += 1
        let reads = NorthboundPassReads()
        passReads = reads
        defer {
            passReadsRevision += 1
            passReads = nil
        }
        return await NorthboundPassReads.$currentPass.withValue(reads.pass) { await body() }
        #else
        return await body()
        #endif
    }

    #if os(Linux)
    /// The table as this pass already read it if `isEnough` accepts that, or else
    /// as it is now. Work outside the pass always reads it.
    func passRead<Table>(
        _ table: WritableKeyPath<NorthboundPassReads, Table?>, isEnough: (Table) -> Bool,
        read: () async throws -> Table
    ) async throws -> Table {
        guard let pass = NorthboundPassReads.currentPass, pass == passReads?.pass else { return try await read() }
        if let known = passReads?[keyPath: table], isEnough(known) { return known }
        let revision = passReadsRevision
        let current = try await read()
        // A row that changed while the table was on its way may be in there as it was.
        if revision == passReadsRevision { passReads?[keyPath: table] = current }
        return current
    }

    /// To be called after changing or deleting a row in place.
    func forgetPassRead<Table>(_ table: WritableKeyPath<NorthboundPassReads, Table?>) {
        passReadsRevision += 1
        passReads?[keyPath: table] = nil
    }

    /// The rows that `references`, which was just read, points to.
    func passRows<Row>(
        _ table: WritableKeyPath<NorthboundPassReads, [String: Row]?>, _ references: [String]?,
        uuid: (Row) -> String?, read: () async throws -> [Row]
    ) async throws -> [Row] {
        guard let references, !references.isEmpty else { return [] }
        let rows = try await passRead(table, isEnough: { known in references.allSatisfy { known[$0] != nil } }) {
            Dictionary(
                try await read().compactMap { row in uuid(row).map { ($0, row) } },
                uniquingKeysWith: { first, _ in first })
        }
        return references.compactMap { rows[$0] }
    }

    /// The managed `DHCP_Options` rows of a network.
    func dhcpRows(of networkID: UUID, isEnough: ([OVNDHCPOptions]) -> Bool) async throws -> [OVNDHCPOptions] {
        guard let ovnManager else { throw NetworkError.notConnected("OVN manager not connected") }
        let rows = try await passRead(\.dhcpOptions, isEnough: { isEnough($0[networkID] ?? []) }) {
            Dictionary(
                grouping: try await ovnManager.getDHCPOptions().compactMap { row in
                    DHCPRowIdentity.ownerNetworkID(row.external_ids).map { ($0, row) }
                }, by: \.0
            ).mapValues { $0.map(\.1) }
        }
        return rows[networkID] ?? []
    }
    #endif
}
