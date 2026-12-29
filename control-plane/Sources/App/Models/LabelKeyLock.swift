import Fluent
import Foundation

/// A label key that only whoever manages the labels of an organization or folder
/// may set, change or remove on what is in it (issue #1842).
///
/// Labels can decide access. Without a lock, a project admin could relabel a VM
/// to take it out of a block that the organization set.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class LabelKeyLock: Model, @unchecked Sendable {
    static let schema = "label_key_locks"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "organization_id")
    var organizationID: UUID

    /// The folder it is set at, or nil for the whole organization.
    @OptionalField(key: "folder_id")
    var folderID: UUID?

    @Field(key: "key")
    var key: String

    /// The user who locked it. The audit log has the machine, if it was one.
    @OptionalField(key: "created_by")
    var createdBy: UUID?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(organizationID: UUID, folderID: UUID?, key: String, createdBy: UUID?) {
        self.organizationID = organizationID
        self.folderID = folderID
        self.key = key
        self.createdBy = createdBy
    }

    /// The place it is set at.
    var place: IAMNode {
        folderID.map { IAMNode(type: .organizationalUnit, id: $0) }
            ?? IAMNode(type: .organization, id: organizationID)
    }
}
