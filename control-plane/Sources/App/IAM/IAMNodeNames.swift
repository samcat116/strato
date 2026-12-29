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
}
