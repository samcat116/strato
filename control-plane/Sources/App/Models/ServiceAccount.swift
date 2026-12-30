import Fluent
import Foundation
import Vapor

/// A machine principal owned by a project (issue #491).
///
/// A service account is the durable identity that SPIFFE workloads
/// authenticate *as*: `workload_registrations` rows map SPIFFE IDs to it, and
/// role bindings name it with `principal_type = service_account`. It is also
/// a resource in the IAM tree (`IAMNodeType.serviceAccount`, parent: its
/// project), so access to the account itself is governed by ordinary policies.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class ServiceAccount: Model, Content, @unchecked Sendable {
    static let schema = "service_accounts"

    @ID(key: .id)
    var id: UUID?

    /// Unique within the project.
    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var accountDescription: String

    @Parent(key: "project_id")
    var project: Project

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(id: UUID? = nil, name: String, description: String = "", projectID: UUID) {
        self.id = id
        self.name = name
        self.accountDescription = description
        self.$project.id = projectID
        self.labels = [:]
        self.annotations = [:]
    }

    static func ids(in projects: [UUID], on db: any Database) async throws -> [UUID] {
        guard !projects.isEmpty else { return [] }
        return try await query(on: db).filter(\.$project.$id ~~ projects).all(\.$id)
    }
}
