import Fluent
import Foundation
import SQLKit
import StratoShared

/// Rewrites addresses that were stored as typed.
///
/// Network subnets and security group rules kept host bits (`10.0.0.5/24`),
/// which OVN refuses. The parser of the time also let leading zeros, signs and
/// empty pieces through (`010.0.0.0//24`). Today's parser refuses those, so a
/// row that still held one could no longer be used or corrected.
struct NormalizeStoredNetworkRanges: AsyncMigration {
    private struct Network: Decodable {
        let id: UUID
        let subnet: String
        let gateway: String?
        let dns_servers: String?
    }

    private struct Rule: Decodable {
        let id: UUID
        let security_group_id: UUID
        let remote_cidr: String
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }

            let networks = try await sql.raw("SELECT id, subnet, gateway, dns_servers FROM logical_networks FOR UPDATE")
                .all(decoding: Network.self)
            for network in networks {
                let subnet = Self.range(network.subnet)
                let gateway = network.gateway.map(Self.address)
                let dnsServers = network.dns_servers.map { servers in
                    servers.split(separator: ",").map { Self.address(String($0)) }.joined(separator: ",")
                }
                guard subnet != network.subnet || gateway != network.gateway || dnsServers != network.dns_servers
                else { continue }
                try await sql.raw(
                    """
                    UPDATE logical_networks
                    SET subnet = \(bind: subnet), gateway = \(bind: gateway), dns_servers = \(bind: dnsServers)
                    WHERE id = \(bind: network.id)
                    """
                ).run()
                _ = try await DesiredStateGenerationWriter.advance(
                    schema: LogicalNetwork.schema, id: network.id, on: db)
            }

            let rules = try await sql.raw(
                """
                SELECT id, security_group_id, remote_cidr FROM security_group_rules
                WHERE remote_cidr IS NOT NULL FOR UPDATE
                """
            ).all(decoding: Rule.self)
            var changedGroups: Set<UUID> = []
            for rule in rules {
                let range = Self.range(rule.remote_cidr)
                guard range != rule.remote_cidr else { continue }
                try await sql.raw(
                    "UPDATE security_group_rules SET remote_cidr = \(bind: range) WHERE id = \(bind: rule.id)"
                ).run()
                changedGroups.insert(rule.security_group_id)
            }
            // Agents skip a group whose generation they have already applied.
            for group in changedGroups {
                _ = try await DesiredStateGenerationWriter.advance(schema: SecurityGroup.schema, id: group, on: db)
            }
        }
    }

    /// The canonical form names the same network, so there is nothing to undo.
    func revert(on database: any Database) async throws {}

    /// `text` as a network without host bits, read the way it was accepted.
    /// Text that never was a range stays as it is.
    static func range(_ text: String) -> String {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]) else { return text }
        let plain = "\(address(String(parts[0])))/\(prefix)"
        return IPv4CIDR(plain)?.description ?? IPv6CIDR(plain)?.description ?? text
    }

    /// `text` as a plain address, read the way it was accepted.
    static func address(_ text: String) -> String {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        if octets.count == 4, octets.allSatisfy({ $0 != nil }) {
            return octets.compactMap { $0.map(String.init) }.joined(separator: ".")
        }
        return IPv6Address.canonicalize(text.replacingOccurrences(of: "+", with: "")) ?? text
    }
}
