import AsyncHTTPClient
import Fluent
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import SQLKit
import Vapor
import X509

/// Signs guest certificates. Which organization, name and lifetime are the
/// caller's decisions, made from the database (`GuestCertificatePolicy`): an
/// authority is never handed anything an agent chose except a public key, inside
/// a signing request that proves the agent holds the private one.
protocol GuestCertificateAuthority: Sendable {
    /// Make sure the organization's certificates can be signed. Safe to repeat.
    /// It waits for another service, so call it before opening the transaction
    /// that turns issuance on.
    func prepare(organizationID: UUID, on db: any Database) async throws -> GuestSigner

    func issue(_ order: GuestCertificateOrder, on db: any Database) async throws -> IssuedGuestCertificate
}

/// The certificate authority of one organization.
struct GuestSigner: Sendable, Equatable {
    enum Change: String, Sendable {
        case created
        /// The key service had lost the old one. Every host needs the new root.
        case replaced
        case retired
    }

    let trustDomain: String
    let bundleSequence: Int64
    /// What this call did to it, or nil if it found everything in place.
    let change: Change?
}

struct GuestCertificateOrder: Sendable {
    let organizationID: UUID
    let identity: SPIFFEIdentity
    let signingRequest: CertificateSigningRequest
    let lifetime: TimeInterval
}

struct IssuedGuestCertificate: Sendable {
    /// DER, leaf first, without the root.
    let chain: [Data]
    /// DER roots of the organization's trust domain.
    let bundle: [Data]
    let bundleSequence: Int64
    let notAfter: Date
}

enum GuestCertificateAuthorityError: Error, Equatable {
    /// The organization has no signer, or has been deleted.
    case noSigner
    /// The order names a trust domain that isn't the organization's.
    case trustDomainMismatch
}

/// What came of asking a signer, as a metric label. Together with the
/// organization it separates "nobody can be issued anything" from "this
/// organization can't".
enum GuestSignerResult: String, Sendable, CaseIterable {
    case ok
    case noSigner = "no_signer"
    case trustDomainMismatch = "trust_domain_mismatch"
    /// The key service said no: a wrong secret, or a rule in its configuration.
    case refused = "key_service_refused"
    /// It answered with an error of its own, which is also how OpenBao says that
    /// it is sealed or has no such signer.
    case failed = "key_service_error"
    case unreachable = "key_service_unreachable"
    case internalError = "internal_error"

    init(_ error: any Error) {
        self =
            switch error {
            case GuestCertificateAuthorityError.noSigner: .noSigner
            case GuestCertificateAuthorityError.trustDomainMismatch: .trustDomainMismatch
            case KeyServiceClient.Failure.status(let code, _): code < 500 ? .refused : .failed
            case KeyServiceClient.Failure.unreadableAnswer: .failed
            // Everything else that the client throws is AsyncHTTPClient's or NIO's.
            case is HTTPClientError, is ChannelError, is NIOConnectionError, is IOError, is NIOSSLError:
                .unreachable
            default: .internalError
            }
    }
}

/// One certificate authority per organization, whose key is created in the key
/// service and stays there (ADR 0018). The database holds only the public half:
/// the trust domain's name and its roots.
struct KeyServiceCertificateAuthority: GuestCertificateAuthority {
    /// Long, because nothing rotates these keys yet (STR-22).
    static let rootLifetime: TimeInterval = 3650 * 24 * 3600

    let platformTrustDomain: String
    let keyService: KeyServiceClient

    /// The whole id: the key service refuses a second signer of the same name.
    static func issuerName(forOrganization organizationID: UUID) -> String {
        "org-\(organizationID.uuidString.lowercased())"
    }

    func prepare(organizationID: UUID, on db: any Database) async throws -> GuestSigner {
        let trustDomain = OrgTrustDomain.trustDomain(
            forOrganization: organizationID, platformTrustDomain: platformTrustDomain)
        let issuer = try await keyService.issuer(
            named: Self.issuerName(forOrganization: organizationID), trustDomain: trustDomain,
            lifetime: Self.rootLifetime)
        let root = try Certificate(pemEncoded: issuer.certificate).serializeAsPEM().pemString

        guard let sql = db as? any SQLDatabase else { throw GuestCertificateAuthorityError.noSigner }
        // Two statements, because the name is unique too: an upsert on the
        // organization alone fails when another replica inserts at the same time.
        struct Inserted: Decodable { let id: UUID }
        let inserted = try await sql.raw(
            """
            INSERT INTO org_trust_domains
                (id, organization_id, trust_domain, phase, bundle_pem, created_at, updated_at)
            VALUES (\(bind: UUID()), \(bind: organizationID), \(bind: trustDomain), 'active', \(bind: root), now(), now())
            ON CONFLICT DO NOTHING
            RETURNING id
            """
        ).first(decoding: Inserted.self)
        // The root changes only if the key service lost its data and made a new
        // one. The sequence then tells every host to replace its bundle.
        struct Row: Decodable {
            let trust_domain: String
            let bundle_sequence: Int64
            let replaced: Bool
        }
        let row = try await sql.raw(
            """
            UPDATE org_trust_domains AS domain SET
                phase = 'active',
                bundle_sequence = domain.bundle_sequence + CASE WHEN previous.replaced THEN 1 ELSE 0 END,
                bundle_pem = \(bind: root),
                updated_at = now()
            FROM (
                SELECT id, COALESCE(bundle_pem <> \(bind: root), false) AS replaced
                FROM org_trust_domains
                WHERE organization_id = \(bind: organizationID) AND phase <> 'deleting'
                FOR UPDATE
            ) AS previous
            WHERE domain.id = previous.id
            RETURNING domain.trust_domain, domain.bundle_sequence, previous.replaced
            """
        ).first(decoding: Row.self)
        guard let row else { throw GuestCertificateAuthorityError.noSigner }
        return GuestSigner(
            trustDomain: row.trust_domain, bundleSequence: row.bundle_sequence,
            change: inserted != nil ? .created : row.replaced ? .replaced : nil)
    }

    func issue(_ order: GuestCertificateOrder, on db: any Database) async throws -> IssuedGuestCertificate {
        guard
            let domain = try await OrgTrustDomain.query(on: db)
                .filter(\.$organizationID == order.organizationID).first(),
            domain.phase == .active, let bundle = domain.bundlePEM
        else { throw GuestCertificateAuthorityError.noSigner }
        guard domain.trustDomain == order.identity.trustDomain else {
            throw GuestCertificateAuthorityError.trustDomainMismatch
        }

        let signed = try await keyService.sign(
            issuer: Self.issuerName(forOrganization: order.organizationID),
            request: try order.signingRequest.serializeAsPEM().pemString,
            spiffeID: order.identity.uri, lifetime: order.lifetime)
        let leaf = try Certificate(pemEncoded: signed.certificate)
        return IssuedGuestCertificate(
            chain: [Data(try leaf.serializeAsPEM().derBytes)],
            bundle: [Data(try Certificate(pemEncoded: bundle).serializeAsPEM().derBytes)],
            bundleSequence: domain.bundleSequence,
            notAfter: leaf.notValidAfter)
    }
}

/// What an installation without a key service has.
struct UnconfiguredCertificateAuthority: GuestCertificateAuthority {
    func prepare(organizationID: UUID, on db: any Database) async throws -> GuestSigner {
        throw Abort(
            .serviceUnavailable,
            reason: "This installation has no key service, which certificates need. "
                + "Set KEY_SERVICE_ADDRESS and KEY_SERVICE_SECRET")
    }

    func issue(_ order: GuestCertificateOrder, on db: any Database) async throws -> IssuedGuestCertificate {
        throw GuestCertificateAuthorityError.noSigner
    }
}

extension Application {
    private struct GuestCertificateAuthorityKey: StorageKey {
        typealias Value = any GuestCertificateAuthority
    }

    var guestCertificateAuthority: any GuestCertificateAuthority {
        get { storage[GuestCertificateAuthorityKey.self] ?? UnconfiguredCertificateAuthority() }
        set { setStorageValue(GuestCertificateAuthorityKey.self, to: newValue) }
    }

    func configureKeyService(configuration: ControlPlaneConfiguration) throws {
        guard let keyService = try KeyServiceClient.Configuration.fromConfiguration(configuration) else { return }
        guestCertificateAuthority = KeyServiceCertificateAuthority(
            platformTrustDomain: configuration.requiredString(.spireTrustDomain),
            keyService: KeyServiceClient(configuration: keyService, http: http.client.shared))
    }
}
