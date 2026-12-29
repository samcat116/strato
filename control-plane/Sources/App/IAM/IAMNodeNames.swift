import Fluent
import Foundation
import SQLKit

/// The names people know resources and their containers by.
enum IAMNodeNames {
    /// Display names, read straight from each type's table.
    static func names(of nodes: [IAMNode], on db: any Database) async throws -> [IAMNode: String] {
        guard let sql = db as? any SQLDatabase else { return [:] }
        var names: [IAMNode: String] = [:]
        if nodes.contains(.platform) { names[.platform] = "Whole installation" }
        for (type, members) in Dictionary(grouping: Set(nodes), by: \.type) {
            guard let table = type.table else { continue }
            let column =
                switch type {
                case .floatingIP: "address"
                case .user: "username"
                default: "name"
                }
            let rows = try await sql.select().column("id").column(column).from(table)
                .where("id", .in, members.map(\.id)).all()
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                names[IAMNode(type: type, id: id)] = try row.decode(column: column, as: String.self)
            }
        }
        return names
    }

    /// The name of the project each resource is in, for the ones that are in one.
    static func projects(of nodes: [IAMNode], on db: any Database) async throws -> [IAMNode: String] {
        guard let sql = db as? any SQLDatabase else { return [:] }
        var projects: [IAMNode: String] = [:]
        for (type, members) in Dictionary(grouping: Set(nodes), by: \.type) {
            guard type.isInProject, let table = type.table else { continue }
            let rows = try await sql.raw(
                """
                SELECT r.id, projects.name FROM \(ident: table) r JOIN projects ON projects.id = r.project_id
                WHERE r.id = ANY(\(bind: members.map(\.id)))
                """
            ).all()
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                projects[IAMNode(type: type, id: id)] = try row.decode(column: "name", as: String.self)
            }
        }
        return projects
    }
}

extension IAMNodeType {
    /// What a sentence calls it.
    var label: String {
        switch self {
        case .organizationalUnit: "folder"
        case .virtualMachine: "VM"
        case .vmSnapshot: "VM checkpoint"
        case .floatingIP: "floating IP"
        case .dnsZone: "DNS zone"
        case .dnsRecord: "DNS record"
        default: rawValue.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Whether its rows name the project they are in. A DNS record is in one
    /// through its zone.
    var isInProject: Bool {
        switch self {
        case .virtualMachine, .sandbox, .image, .network, .floatingIP, .loadBalancer, .bucket, .securityGroup, .dnsZone,
            .volume, .volumeSnapshot, .sandboxSnapshot, .vmSnapshot, .serviceAccount:
            true
        case .organization, .organizationalUnit, .project, .dnsRecord, .site, .agent, .user, .platform:
            false
        }
    }
}
