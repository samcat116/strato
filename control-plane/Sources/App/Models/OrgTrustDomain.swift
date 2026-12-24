import Fluent
import Foundation
import Vapor

/// Where an organization's trust domain is in its life. The other values the
/// database enum allows belonged to a design with one SPIRE server per
/// organization and are never written.
enum OrgTrustDomainPhase: String, Codable, Sendable {
    case pending
    case provisioning
    case active
    case failed
    /// The organization is gone and nothing is signed for it any more. The row
    /// stays, so nothing can claim the name again. Its key stays in the key
    /// service, where the control plane has no right to delete keys.
    case deleting
}

/// The SPIFFE trust domain in which one organization's guests get certificates
/// (STR-167). Agents, the control plane and guest JWT-SVIDs stay in the
/// platform's own domain.
///
/// `organization_id` has no foreign key: the row outlives the organization.
/// The row is created when the first guest of an organization has certificates
/// turned on.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class OrgTrustDomain: Model, @unchecked Sendable {
    static let schema = "org_trust_domains"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "organization_id")
    var organizationID: UUID

    /// Immutable: it is part of every certificate ever issued under it.
    @Field(key: "trust_domain")
    var trustDomain: String

    @Enum(key: "phase")
    var phase: OrgTrustDomainPhase

    /// The PEM root that certificates in this domain chain to. Its key is in the
    /// key service and nowhere else.
    @OptionalField(key: "bundle_pem")
    var bundlePEM: String?

    /// Rises whenever `bundlePEM` changes.
    @Field(key: "bundle_sequence")
    var bundleSequence: Int64

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    /// `on: .none`: Fluent's soft delete would hide the row from the check that
    /// refuses to reuse its name.
    @Timestamp(key: "deleted_at", on: .none)
    var deletedAt: Date?

    init() {}

    /// `org-<16 hex digits of the organization id>.<platform domain>`. The
    /// digits are a label: an organization is always looked up by row, never by
    /// taking this string apart.
    static func trustDomain(forOrganization organizationID: UUID, platformTrustDomain: String) -> String {
        let label = organizationID.uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        return "org-\(label).\(platformTrustDomain)".lowercased()
    }

    /// Stop signing for an organization that is being deleted. Certificates
    /// already issued stay valid until they expire. Returns the signer that this
    /// retired, or nil if there was none.
    @discardableResult
    static func retire(organizationID: UUID, on db: any Database) async throws -> GuestSigner? {
        guard let domain = try await query(on: db).filter(\.$organizationID == organizationID).first()
        else { return nil }
        domain.phase = .deleting
        domain.deletedAt = Date()
        try await domain.save(on: db)
        return GuestSigner(
            trustDomain: domain.trustDomain, bundleSequence: domain.bundleSequence, change: .retired)
    }
}
