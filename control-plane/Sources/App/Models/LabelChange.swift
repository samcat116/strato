import Fluent
import Foundation
import SQLKit
import Vapor

/// One label that was added, changed or removed (issue #1839).
///
/// Labels are for access decisions, so changing one can change who reaches a
/// resource. The labels a resource had at any time are its changes up to then,
/// replayed. Annotations have no history: nothing decides access on them.
///
/// Database triggers write these rows, and nothing else may (see
/// `RecordLabelChanges`). They are never updated or swept.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class LabelChange: Model, @unchecked Sendable {
    static let schema = "label_changes"

    @ID(key: .id)
    var id: UUID?

    /// An `IAMNodeType`, as text: the history has to stay readable when that
    /// schema moves on.
    @Field(key: "resource_type")
    var resourceType: String

    @Field(key: "resource_id")
    var resourceID: UUID

    /// What the resource was called at the time. A floating IP goes by its address.
    @OptionalField(key: "resource_name")
    var resourceName: String?

    /// The organization the resource was in at the time, whose administrators
    /// may read the change.
    @OptionalField(key: "organization_id")
    var organizationID: UUID?

    @OptionalField(key: "project_id")
    var projectID: UUID?

    @Field(key: "key")
    var key: String

    /// Nil when the label was added.
    @OptionalField(key: "old_value")
    var oldValue: String?

    /// Nil when the label was removed.
    @OptionalField(key: "new_value")
    var newValue: String?

    /// `system` for a change nobody was named for, and for the labels that were
    /// there when the history began.
    @Enum(key: "actor_type")
    var actorType: MutationActorType

    @OptionalField(key: "actor_id")
    var actorID: UUID?

    @Field(key: "created_at")
    var createdAt: Date

    init() {}

    /// Names `actor` as whoever changes labels in the rest of this transaction.
    ///
    /// Refused outside a transaction, where the name would be gone before the
    /// change is saved. Prefer `save(labelsBy:on:)` where the save is at hand.
    static func attribute(to actor: MutationActor, on db: any Database) async throws {
        guard db.inTransaction else {
            throw Abort(.internalServerError, reason: "Naming who changes labels takes a transaction")
        }
        guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
        let value = [actor.type.rawValue, actor.id?.uuidString].compactMap(\.self).joined(separator: ":")
        try await sql.raw("SELECT set_config('strato.label_actor', \(bind: value), true)").run()
    }
}

extension LabeledResource where Self: Model, IDValue == UUID {
    /// Saves this resource, and has the history of its labels name `actor`.
    /// `labels` is what an update changes of them, or what a new resource starts
    /// with, as the request was allowed to.
    func save(
        labelsBy actor: MutationActor, authorized labels: (any AuthorizedLabels)? = nil, on db: any Database
    ) async throws {
        try await db.transaction { db in
            try await LabelChange.attribute(to: actor, on: db)
            try await labels?.apply(to: self, on: db)
            try await self.save(on: db)
        }
    }
}
