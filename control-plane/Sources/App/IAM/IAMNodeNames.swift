import Fluent
import Foundation
import SQLKit

/// The names people know resources and their containers by.
enum IAMNodeNames {
    /// Display names, read straight from each type's table.
    static func names(of nodes: [IAMNode], on db: any Database) async throws -> [IAMNode: String] {
        guard let sql = db as? any SQLDatabase else { return [:] }
        var names: [IAMNode: String] = [:]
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
            let rows = try await sql.select()
                .column(SQLColumn("id", table: table)).column(SQLColumn("name", table: Project.schema))
                .from(table)
                .join(
                    Project.schema, on: SQLColumn("project_id", table: table), .equal,
                    SQLColumn("id", table: Project.schema)
                )
                .where(SQLColumn("id", table: table), .in, members.map(\.id)).all()
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                projects[IAMNode(type: type, id: id)] = try row.decode(column: "name", as: String.self)
            }
        }
        return projects
    }
}

extension IAMNodeType {
    /// Whether its rows name the project they are in. A DNS record is in one
    /// through its zone.
    var isInProject: Bool {
        switch self {
        case .virtualMachine, .sandbox, .image, .network, .floatingIP, .loadBalancer, .securityGroup, .dnsZone,
            .volume, .volumeSnapshot, .sandboxSnapshot, .vmSnapshot, .serviceAccount:
            true
        case .organization, .organizationalUnit, .project, .dnsRecord, .site, .agent, .user, .platform:
            false
        }
    }
}
