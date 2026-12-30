import Fluent
import Foundation
import Vapor

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class SCIMExternalID: Model, @unchecked Sendable {
    static let schema = "scim_external_ids"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "organization_id")
    var organization: Organization

    @Field(key: "resource_type")
    var resourceType: String  // "User" or "Group"

    @Field(key: "external_id")
    var externalId: String

    @Field(key: "internal_id")
    var internalId: UUID

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        organizationID: UUID,
        resourceType: String,
        externalId: String,
        internalId: UUID
    ) {
        self.id = id
        self.$organization.id = organizationID
        self.resourceType = resourceType
        self.externalId = externalId
        self.internalId = internalId
    }
}

extension SCIMExternalID: Content {}

// MARK: - Resource Type

extension SCIMExternalID {
    enum ResourceType: String, Codable, Sendable {
        case user = "User"
        case group = "Group"
    }
}

// MARK: - Helper Methods

extension SCIMExternalID {
    /// Find internal ID by external ID for a specific resource type in an organization
    static func findInternalID(
        externalId: String,
        resourceType: ResourceType,
        organizationID: UUID,
        on db: Database
    ) async throws -> UUID? {
        let mapping = try await SCIMExternalID.query(on: db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$resourceType == resourceType.rawValue)
            .filter(\.$externalId == externalId)
            .first()

        return mapping?.internalId
    }

    /// Find external ID by internal ID for a specific resource type in an organization
    static func findExternalID(
        internalId: UUID,
        resourceType: ResourceType,
        organizationID: UUID,
        on db: Database
    ) async throws -> String? {
        let mapping = try await SCIMExternalID.query(on: db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$resourceType == resourceType.rawValue)
            .filter(\.$internalId == internalId)
            .sort(\.$updatedAt, .descending)
            .first()

        return mapping?.externalId
    }

    /// Has other changes to the external IDs of an organization wait until the
    /// transaction ends. A transaction that may change one takes this lock first,
    /// before it locks system admins or any row.
    static func lock(organizationID: UUID, on transaction: any Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(
            .object(.scimExternalID, id: organizationID), on: transaction)
    }

    /// Create or update an external ID mapping. A resource has one external ID, so
    /// the one it had before stops finding it: OIDC sign-in goes by it too.
    ///
    /// Part of the caller's transaction, if there is one. The lock is for callers
    /// that don't hold it yet; taking it again in the same transaction is free.
    static func upsert(
        organizationID: UUID,
        resourceType: ResourceType,
        externalId: String,
        internalId: UUID,
        on db: Database
    ) async throws {
        try await db.transaction { transaction in
            try await lock(organizationID: organizationID, on: transaction)
            let mappings = SCIMExternalID.query(on: transaction)
                .filter(\.$organization.$id == organizationID)
                .filter(\.$resourceType == resourceType.rawValue)
            try await mappings.copy()
                .filter(\.$internalId == internalId)
                .filter(\.$externalId != externalId)
                .delete()
            if let existing = try await mappings.copy().filter(\.$externalId == externalId).first() {
                guard existing.internalId != internalId else { return }
                existing.internalId = internalId
                try await existing.save(on: transaction)
            } else {
                try await SCIMExternalID(
                    organizationID: organizationID, resourceType: resourceType.rawValue,
                    externalId: externalId, internalId: internalId
                ).save(on: transaction)
            }
        }
    }

    /// Delete mapping for a specific internal resource
    static func deleteMapping(
        internalId: UUID,
        resourceType: ResourceType,
        organizationID: UUID,
        on db: Database
    ) async throws {
        try await SCIMExternalID.query(on: db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$resourceType == resourceType.rawValue)
            .filter(\.$internalId == internalId)
            .delete()
    }
}
