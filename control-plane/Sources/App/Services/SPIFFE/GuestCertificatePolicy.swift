import Fluent
import Foundation
import StratoShared
import Vapor

/// Decides whether a guest may have an X.509 certificate, and under which name
/// (STR-167). Everything it looks at is the control plane's own record.
///
/// Desired-state assembly and the issuing endpoint both ask here, so an agent
/// is never told to fetch a certificate that it would then be refused, and
/// gets none that it was not told about.
///
/// The hosting agent's organization is deliberately not compared with the
/// guest's: a platform-owned host may run any organization's guests, and
/// whether this host may is what placement already decided.
enum GuestCertificatePolicy {

    struct Guest: Sendable {
        let kind: GuestKind
        let id: UUID
        let hostID: String?
        let placementGeneration: Int64?
        /// Whether the guest is meant to have a live process at all.
        let runs: Bool
        let projectID: UUID

        init(_ vm: VM) throws {
            self.kind = .vm
            self.id = try vm.requireID()
            self.hostID = vm.hypervisorId
            self.placementGeneration = vm.placementGeneration
            self.runs = vm.desiredStatus == .running || vm.desiredStatus == .paused
            self.projectID = vm.$project.id
        }

        init(_ sandbox: Sandbox) throws {
            self.kind = .sandbox
            self.id = try sandbox.requireID()
            self.hostID = sandbox.hypervisorId
            self.placementGeneration = sandbox.placementGeneration
            self.runs = sandbox.desiredStatus == .running
            self.projectID = sandbox.$project.id
        }
    }

    enum GuestKind: String, Sendable {
        case vm
        case sandbox
    }

    /// - Parameters:
    ///   - placementGeneration: the one the agent presents. A host that lost the
    ///     guest and got it back holds an older one, and must hear the new one
    ///     through its desired state before it is served.
    ///   - organizationTrustDomain: the domain of the organization that owns the
    ///     guest's project now. After a project moves to another organization it
    ///     no longer matches the registered name, and issuance stops until
    ///     someone with rights there turns it on again.
    static func identity(
        for guest: Guest,
        agentID: UUID,
        placementGeneration: Int64,
        registration: GuestIdentity.RegistrationReference?,
        organizationTrustDomain: String?
    ) throws(GuestIdentityRefusal) -> SPIFFEIdentity {
        guard guest.hostID == agentID.uuidString else { throw .notPlacedHere }
        guard let registration else { throw .identityRevoked }
        guard let name = registration.certificateSPIFFEID, let identity = SPIFFEIdentity(uri: name) else {
            throw .issuanceDisabled
        }
        guard guest.placementGeneration == placementGeneration else { throw .stalePlacement }
        guard guest.runs else { throw .notRunning }
        guard identity.trustDomain == organizationTrustDomain else { throw .organizationMismatch }
        return identity
    }

    /// The assignments to send an agent for its guests. Guests without one are
    /// absent. Costs nothing beyond the registrations while no guest on the
    /// host has issuance turned on.
    static func assignments(
        for guests: [Guest],
        agentID: UUID,
        registrations: [UUID: GuestIdentity.RegistrationReference],
        on db: any Database
    ) async throws -> [UUID: GuestCertificateAssignment] {
        let candidates = guests.filter { registrations[$0.id]?.certificateSPIFFEID != nil }
        guard !candidates.isEmpty else { return [:] }

        let organizations = try await organizationIDs(ofProjects: Set(candidates.map(\.projectID)), on: db)
        let domains = try await OrgTrustDomain.query(on: db)
            .filter(\.$organizationID ~~ Set(organizations.values)).all()
        let domainByOrganization = Dictionary(
            uniqueKeysWithValues: domains.map { ($0.organizationID, $0.trustDomain) })

        var result: [UUID: GuestCertificateAssignment] = [:]
        for guest in candidates {
            guard let placement = guest.placementGeneration,
                let identity = try? identity(
                    for: guest, agentID: agentID, placementGeneration: placement,
                    registration: registrations[guest.id],
                    organizationTrustDomain: organizations[guest.projectID].flatMap { domainByOrganization[$0] })
            else { continue }
            result[guest.id] = GuestCertificateAssignment(
                spiffeId: identity.uri, placementGeneration: placement)
        }
        return result
    }

    private static func organizationIDs(
        ofProjects projectIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: UUID] {
        let projects = try await Project.query(on: db)
            .filter(\.$id ~~ projectIDs).with(\.$organizationalUnit).all()
        return Dictionary(
            uniqueKeysWithValues: projects.compactMap { project in
                guard let id = project.id,
                    let organization = project.$organization.id ?? project.organizationalUnit?.$organization.id
                else { return nil }
                return (id, organization)
            })
    }
}

/// `{"enabled": true}`, the body of the two `certificate-issuance` routes.
struct GuestCertificateIssuanceRequest: Content {
    let enabled: Bool
}

extension WorkloadRegistration {

    /// Let this guest have certificates in `trustDomain`, or in none when that is
    /// nil. Call with the guest's row locked.
    ///
    /// Turning it on composes the name again, so after a project has moved to
    /// another organization the guest gets a name in the new one. Turning it off
    /// keeps the name reserved; certificates already issued stay valid until they
    /// expire.
    ///
    /// Returns whether that changed anything.
    @discardableResult
    func setCertificateIssuance(inTrustDomain trustDomain: String?, on db: any Database) async throws -> Bool {
        let before = (certificateIssuanceEnabled, certificateSPIFFEID)
        if let trustDomain {
            let path: String
            if let vmID = $vm.id {
                path = GuestIdentity.path(forVM: vmID)
            } else if let sandboxID = $sandbox.id {
                path = GuestIdentity.path(forSandbox: sandboxID)
            } else {
                throw Abort(.conflict, reason: "Only VMs and sandboxes can be issued certificates")
            }
            certificateSPIFFEID = SPIFFEIdentity(trustDomain: trustDomain, path: path).uri
        }
        certificateIssuanceEnabled = trustDomain != nil
        try await save(on: db)
        return before != (certificateIssuanceEnabled, certificateSPIFFEID)
    }
}

extension GuestCertificatePolicy {
    /// The trust domain for a new certificate name in this project, whose
    /// organization gets a signer if it has none. Call it before opening the
    /// transaction that uses the answer.
    static func trustDomain(forProject projectID: UUID, req: Request) async throws -> String {
        let (organizationID, signer) = try await signer(
            forProject: projectID, authority: req.application.guestCertificateAuthority, on: req.db)
        if let change = signer.change {
            await GuestIdentityAudit.signerChanged(
                change, organizationID: organizationID, trustDomain: signer.trustDomain,
                bundleSequence: signer.bundleSequence, req: req)
        }
        return signer.trustDomain
    }

    static func signer(
        forProject projectID: UUID, authority: any GuestCertificateAuthority, on db: any Database
    ) async throws -> (organizationID: UUID, signer: GuestSigner) {
        guard
            let organizationID = try await Project.find(projectID, on: db)?.getRootOrganizationId(on: db)
        else {
            throw Abort(
                .conflict, reason: "Certificates are signed by an organization, and this project belongs to none")
        }
        let started = ContinuousClock.now
        do {
            let signer = try await authority.prepare(organizationID: organizationID, on: db)
            Telemetry.recordGuestSignerRequest(
                .prepare, organizationID: organizationID, result: .ok, elapsed: .now - started)
            return (organizationID, signer)
        } catch {
            Telemetry.recordGuestSignerRequest(
                .prepare, organizationID: organizationID, result: GuestSignerResult(error), elapsed: .now - started)
            db.logger.error(
                "Could not prepare an organization's certificate signer",
                metadata: [
                    "organizationId": .string(organizationID.uuidString), "error": .string(String(reflecting: error)),
                ])
            guard error as? GuestCertificateAuthorityError != .notConfigured else {
                throw Abort(
                    .serviceUnavailable,
                    reason: "This installation has no key service, which certificates need. "
                        + "Set KEY_SERVICE_ADDRESS and KEY_SERVICE_SECRET")
            }
            throw Abort(.serviceUnavailable, reason: "The key service could not be used. Try again later")
        }
    }
}
