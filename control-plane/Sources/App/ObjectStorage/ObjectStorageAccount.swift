import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// The space that a project reserved on a site's S3 gateway. The gateway has it
/// as an account, whose quota is the reserved size (ADR 0014).
final class ObjectStorageAccount: Model, @unchecked Sendable {
    static let schema = "object_storage_accounts"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "gateway_id")
    var gateway: ObjectStorageGateway

    @Parent(key: "project_id")
    var project: Project

    /// The account's name on the gateway: `RGW` and 17 digits.
    @Field(key: "account_id")
    var accountID: String

    /// The Ceph tenant of the project's organization. See `ObjectStorageTenant`.
    @Field(key: "tenant")
    var tenant: String

    @Field(key: "reserved_bytes")
    var reservedBytes: Int64

    /// The most that the gateway may still let the project store. More than
    /// `reservedBytes` after that shrank, until an agent has told the gateway.
    @Field(key: "allowed_bytes")
    var allowedBytes: Int64

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    /// Why the agent couldn't bring the gateway to `generation`.
    @OptionalField(key: "last_error")
    var lastError: String?

    /// Set once the space was given up. The row stays until the gateway no
    /// longer has the account.
    @OptionalField(key: "deletion_requested_at")
    var deletionRequestedAt: Date?

    /// When the agent asked for what follows. See `ObjectStorageUsage`.
    @OptionalField(key: "measured_at")
    var measuredAt: Date?

    /// The same moment by the agent's own clock, which tells a new measurement from
    /// a repeated one.
    @OptionalField(key: "agent_measured_at")
    var agentMeasuredAt: Date?

    @OptionalField(key: "used_bytes")
    var usedBytes: Int64?

    @OptionalField(key: "object_count")
    var objectCount: Int64?

    /// In the 24 hours before. Nil if the gateway keeps no usage log.
    @OptionalField(key: "recent_requests")
    var recentRequests: Int64?

    @OptionalField(key: "recent_received_bytes")
    var recentReceivedBytes: Int64?

    @OptionalField(key: "recent_sent_bytes")
    var recentSentBytes: Int64?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(gatewayID: UUID, projectID: UUID, tenant: String, reservedBytes: Int64) {
        self.$gateway.id = gatewayID
        self.$project.id = projectID
        self.accountID = Self.newAccountID()
        self.tenant = tenant
        self.reservedBytes = reservedBytes
        self.allowedBytes = reservedBytes
        self.generation = 1
        self.observedGeneration = 0
    }

    /// Never the number that `ObjectGatewayClient` asks for to see whether a
    /// gateway has accounts at all.
    static func newAccountID() -> String {
        let digits = String(UInt64.random(in: 1..<100_000_000_000_000_000))
        return "RGW" + String(repeating: "0", count: 17 - digits.count) + digits
    }

    var status: ObjectStorageAccountStatus {
        if deletionRequestedAt != nil { return .deleting }
        if lastError != nil { return .error }
        return observedGeneration == generation ? .ready : .pending
    }
}

enum ObjectStorageAccountStatus: String, Codable, Sendable {
    case pending
    case ready
    case error
    case deleting
}

/// The Ceph tenant of an organization, which is what bucket names are unique
/// in. It is part of a public object's address, so it never changes and says
/// nothing about the organization.
final class ObjectStorageTenant: Model, @unchecked Sendable {
    static let schema = "object_storage_tenants"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "organization_id")
    var organization: Organization

    @Field(key: "name")
    var name: String

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(organizationID: UUID, name: String) {
        self.$organization.id = organizationID
        self.name = name
    }

    /// The tenant of `organizationID`, made on first use.
    static func name(for organizationID: UUID, on db: any Database) async throws -> String {
        guard let sql = db as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw(
            """
            INSERT INTO object_storage_tenants (id, organization_id, name, created_at)
            VALUES (\(bind: UUID()), \(bind: organizationID), \(bind: newName()), now())
            ON CONFLICT (organization_id) DO NOTHING
            """
        ).run()
        guard let tenant = try await query(on: db).filter(\.$organization.$id == organizationID).first() else {
            throw Abort(.internalServerError, reason: "The organization's object storage tenant is missing")
        }
        return tenant.name
    }

    /// Ten characters, of which none is easily taken for another.
    static func newName() -> String {
        let letters = Array("abcdefghjkmnpqrstvwxyz")
        let all = letters + Array("23456789")
        return String([letters.randomElement()!] + (0..<9).map { _ in all.randomElement()! })
    }
}

struct ReserveObjectStorageRequest: Content, ValidatedRequestBody {
    static let maxGB = 1 << 20

    var reservedGB: Int

    mutating func validate() throws {
        guard (1...Self.maxGB).contains(reservedGB) else {
            throw Abort(.badRequest, reason: "'reservedGB' must be between 1 and \(Self.maxGB)")
        }
    }

    var bytes: Int64 { Int64(reservedGB) << 30 }
}

struct ObjectStorageAccountResponse: Content {
    let projectId: UUID
    let siteId: UUID
    /// The URL that S3 clients use.
    let endpoint: String
    let reservedGB: Int
    let status: ObjectStorageAccountStatus
    let lastError: String?
    let accountId: String
    let tenant: String
    /// Nil until it was measured.
    let usage: ObjectStorageAccountUsage?
    let createdAt: Date?
    let updatedAt: Date?

    init(from account: ObjectStorageAccount, on gateway: ObjectStorageGateway) {
        projectId = account.$project.id
        siteId = gateway.$site.id
        endpoint = gateway.endpoint
        reservedGB = Int(account.reservedBytes >> 30)
        status = account.status
        lastError = account.lastError
        accountId = account.accountID
        tenant = account.tenant
        usage = ObjectStorageAccountUsage(of: account)
        createdAt = account.createdAt
        updatedAt = account.updatedAt
    }
}
