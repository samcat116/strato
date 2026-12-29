import Fluent
import FluentSQL
import Foundation
import Vapor

extension Model where IDValue == UUID {
    /// Inserts the row, unless another one already holds one of its unique
    /// keys. Returns whether this call inserted it.
    ///
    /// Use it where two identical requests should both succeed. Catching the
    /// unique violation of `save` instead works only outside a transaction,
    /// because PostgreSQL aborts a transaction on any error. Fluent's timestamps
    /// aren't set here, so set `created_at` before the call.
    @discardableResult
    func insertUnlessPresent(on db: any Database) async throws -> Bool {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        if id == nil { id = UUID() }
        return try await sql.insert(into: Self.schema).fluentModel(self)
            .ignoringConflicts().returning("id").first() != nil
    }

    /// Locks the row until the transaction ends. False when it is gone, for
    /// example because an identical request deleted it a moment ago.
    ///
    /// Call it before a check whose answer must still hold when the write
    /// happens. A model loaded before the call is stale: load it again.
    static func lockRow(_ id: UUID, on db: any Database) async throws -> Bool {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw(
            "SELECT id FROM \(ident: Self.schema) WHERE id = \(bind: id) FOR UPDATE"
        ).first() != nil
    }

    /// Keeps the row from being deleted until the transaction ends, as a
    /// foreign key does while its row is written. Others can still change it.
    /// False when it is gone.
    static func keepRow(_ id: UUID, on db: any Database) async throws -> Bool {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw(
            "SELECT id FROM \(ident: Self.schema) WHERE id = \(bind: id) FOR KEY SHARE"
        ).first() != nil
    }
}
