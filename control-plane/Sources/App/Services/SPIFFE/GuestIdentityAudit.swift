import Fluent
import Foundation
import StratoShared
import Vapor

/// The audit events of guest certificates (STR-175).
///
/// They hold what changed and why: decisions about a guest, never key material,
/// signing requests, certificates or bundles. Renewals are not among them. A
/// guest renews every few minutes for as long as it lives, and a trail full of
/// that hides the one refusal that matters, so those are counted in metrics and
/// written to the log instead.
///
/// `docs/deployment/audit-logging.md` lists the fields.
enum GuestIdentityAudit {

    /// Why a guest's right to certificates ended without anyone turning it off.
    enum Invalidation: String, Sendable {
        case deleted
        /// The guest is on another host. The old one is refused from now on.
        case placementChanged = "placement_changed"
        /// An administrator removed the registration, which can't be undone.
        case revoked
    }

    /// One guest's identity at the moment something happened to it. Taken inside
    /// the transaction that changes it, recorded after that commits.
    struct Subject: Sendable {
        let kind: GuestCertificatePolicy.GuestKind
        let guestID: UUID
        let organizationID: UUID?
        let agentID: String?
        let placementGeneration: Int64?
        let spiffeID: String?

        init(_ guest: GuestCertificatePolicy.Guest, spiffeID: String?, on db: any Database) async throws {
            self.kind = guest.kind
            self.guestID = guest.id
            self.organizationID = try await Project.find(guest.projectID, on: db)?.getRootOrganizationId(on: db)
            self.agentID = guest.hostID
            self.placementGeneration = guest.placementGeneration
            self.spiffeID = spiffeID
        }

        /// Nil for a guest without certificates, which has nothing to lose.
        static func certified(_ guest: GuestCertificatePolicy.Guest, on db: any Database) async throws -> Subject? {
            let registration =
                switch guest.kind {
                case .vm: try await GuestIdentity.registration(forVM: guest.id, on: db)
                case .sandbox: try await GuestIdentity.registration(forSandbox: guest.id, on: db)
                }
            guard let name = registration?.certificateSPIFFEID else { return nil }
            return try await Subject(guest, spiffeID: name, on: db)
        }

        fileprivate var metadata: [String: String] {
            var metadata: [String: String] = [:]
            metadata["agentId"] = agentID
            metadata["placementGeneration"] = placementGeneration.map(String.init)
            metadata["spiffeId"] = spiffeID
            return metadata
        }
    }

    // MARK: - Events

    static func issuanceChanged(to enabled: Bool, for subject: Subject, req: Request) async {
        await record(
            enabled ? .guestIdentityEnabled : .guestIdentityDisabled, subject,
            metadata: ["outcome": enabled ? "enabled" : "disabled"], app: req.application, req: req)
    }

    /// - Parameters:
    ///   - newAgentID: the host the guest is on now, if it moved.
    ///   - req: nil when a report or a sweep caused this rather than a person.
    static func invalidated(
        _ subject: Subject, because reason: Invalidation, newAgentID: String? = nil,
        app: Application, req: Request? = nil
    ) async {
        var metadata = ["outcome": "invalidated", "reason": reason.rawValue]
        metadata["newAgentId"] = newAgentID
        await record(.guestIdentityInvalidated, subject, metadata: metadata, app: app, req: req)
    }

    static func signerChanged(
        _ change: GuestSigner.Change, organizationID: UUID, trustDomain: String, bundleSequence: Int64, req: Request
    ) async {
        let type: AuditEventType =
            switch change {
            case .created: .guestSignerCreated
            case .replaced: .guestSignerReplaced
            case .retired: .guestSignerRetired
            }
        var record = AuditRecord(eventType: type.rawValue)
        record.organizationID = organizationID
        record.resourceType = "organization"
        record.resourceID = organizationID.uuidString
        record.metadata = [
            "outcome": change.rawValue, "trustDomain": trustDomain, "bundleSequence": String(bundleSequence),
        ]
        await attribute(&record, to: req)
        await req.audit.record(record)
    }

    // MARK: - Recording

    private static func record(
        _ type: AuditEventType, _ subject: Subject, metadata: [String: String], app: Application, req: Request?
    ) async {
        var record = AuditRecord(eventType: type.rawValue)
        record.organizationID = subject.organizationID
        record.resourceType = resourceType(of: subject.kind)
        record.resourceID = subject.guestID.uuidString
        record.metadata = subject.metadata.merging(metadata) { $1 }
        if let req { await attribute(&record, to: req) }
        await app.audit.record(record)
    }

    private static func attribute(_ record: inout AuditRecord, to req: Request) async {
        record.userID = req.actingUserID
        record.username = req.auditUsername
        record.apiKeyID = req.apiKey?.id
        record.method = req.method.rawValue
        record.path = req.url.path
        record.sourceIP = req.auditClientIP
        record.metadata = (record.metadata ?? [:]).merging(["correlationID": correlationID(of: req)]) { $1 }
            .merging(await req.auditActorMetadata()) { $1 }
    }

    static func resourceType(of kind: GuestCertificatePolicy.GuestKind) -> String {
        switch kind {
        case .vm: "virtual_machine"
        case .sandbox: "sandbox"
        }
    }

    /// The id under which the request's log lines can be found. Bounded, because
    /// a caller may choose it with `X-Request-Id`.
    static func correlationID(of req: Request) -> String {
        String(String.UnicodeScalarView(req.id.unicodeScalars.filter { (0x21...0x7E).contains($0.value) }.prefix(128)))
    }
}
