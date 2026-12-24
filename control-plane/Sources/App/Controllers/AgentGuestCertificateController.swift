import Crypto
import Fluent
import Foundation
import StratoShared
import Vapor
import X509

/// `POST /agent/vms/:vmID/x509-svid` and `POST /agent/sandboxes/:sandboxID/x509-svid`:
/// a certificate for a guest that the calling agent hosts (STR-167).
///
/// The agent proves who it is with its own SVID and says which placement it
/// means. The guest's name, organization, signer and lifetime come from the
/// database, and of the signing request only the public key is used.
struct AgentGuestCertificateController: RouteCollection {
    /// One answer for "no such guest", "not on this host" and "revoked", so an
    /// agent can't learn which guests exist elsewhere.
    private static let unavailableReason = "No certificate is available for this guest"

    func boot(routes: any RoutesBuilder) throws {
        // Named as in the other agent routes: the router traps on two names for
        // one position.
        routes.post("agent", "vms", ":vmID", "x509-svid") { req in
            try await issue(req: req, kind: .vm, guestID: req.parameters.get("vmID") ?? "")
        }
        routes.post("agent", "sandboxes", ":sandboxID", "x509-svid") { req in
            try await issue(req: req, kind: .sandbox, guestID: req.parameters.get("sandboxID") ?? "")
        }
    }

    /// Whether `path` is one of the two routes above. The middlewares that let
    /// agent routes through without a user session ask here.
    static func serves(path: String) -> Bool {
        let components = path.split(separator: "/")
        return components.count == 4 && components[0] == "agent"
            && (components[1] == "vms" || components[1] == "sandboxes") && components[3] == "x509-svid"
    }

    private func issue(
        req: Request, kind: GuestCertificatePolicy.GuestKind, guestID: String
    ) async throws -> Response {
        var attempt = Attempt(kind: kind, guestID: guestID)

        guard AgentMTLSAuthenticator.hasClientCertificate(req) else {
            attempt.count(.noClientCertificate)
            throw Abort(.unauthorized, reason: "Guest certificates require an agent client certificate")
        }
        let caller: AuthenticatedAgent
        do {
            caller = try await AgentMTLSAuthenticator.authenticateAgent(req: req)
        } catch {
            attempt.count(.unauthenticated)
            throw error
        }
        attempt.caller = caller.identity.key

        let rateLimit = await req.application.agentGuestIdentityRateLimiter?.hit(
            authenticatedAgent: caller, credential: .x509, request: req)
        if let rateLimit, rateLimit.exceeded {
            await record(attempt, refusal: .rateLimited, status: .tooManyRequests, req: req)
            return rateLimit.limitedResponse()
        }

        let issued: IssuedGuestCertificate
        let identity: SPIFFEIdentity
        let body: GuestCertificateRequest
        do {
            (body, identity, issued) = try await decideAndSign(&attempt, caller: caller, req: req)
        } catch let refusal as GuestIdentityRefusal {
            let abort = Self.answer(to: refusal)
            await record(attempt, refusal: refusal, status: abort.status, req: req)
            throw abort
        }

        attempt.expiresAt = issued.notAfter
        await record(attempt, refusal: nil, status: .ok, req: req)

        let response = Response(
            status: .ok,
            body: .init(
                data: try WireProtocol.makeEncoder().encode(
                    GuestCertificateResponse(
                        spiffeId: identity.uri,
                        placementGeneration: body.placementGeneration,
                        certificateChain: issued.chain,
                        trustBundle: issued.bundle,
                        bundleSequence: issued.bundleSequence,
                        expiresAt: issued.notAfter))))
        response.headers.contentType = HTTPMediaType.json
        response.headers.cacheControl = HTTPHeaders.CacheControl(noStore: true)
        rateLimit?.applyHeaders(to: response)
        return response
    }

    private func decideAndSign(
        _ attempt: inout Attempt, caller: AuthenticatedAgent, req: Request
    ) async throws -> (GuestCertificateRequest, SPIFFEIdentity, IssuedGuestCertificate) {
        guard
            let agentID = try await Agent.query(on: req.db)
                .filter(\.$trustDomain == caller.identity.trustDomain)
                .filter(\.$name == caller.identity.name)
                .first()?.id
        else { throw GuestIdentityRefusal.unknownAgent }
        attempt.agentID = agentID

        guard let guestID = UUID(uuidString: attempt.guestID),
            let bytes = req.body.data,
            let body = try? WireProtocol.makeDecoder().decode(
                GuestCertificateRequest.self, from: Data(bytes.readableBytesView)),
            let signingRequest = Self.provenRequest(in: body.certificateSigningRequest)
        else { throw GuestIdentityRefusal.invalidRequest }
        attempt.placementGeneration = body.placementGeneration

        guard let guest = try await Self.guest(attempt.kind, id: guestID, on: req.db) else {
            throw GuestIdentityRefusal.guestNotFound
        }
        let registration =
            switch attempt.kind {
            case .vm: try await GuestIdentity.registration(forVM: guestID, on: req.db)
            case .sandbox: try await GuestIdentity.registration(forSandbox: guestID, on: req.db)
            }
        attempt.organizationID = try await Project.find(guest.projectID, on: req.db)?
            .getRootOrganizationId(on: req.db)
        attempt.spiffeID = registration?.certificateSPIFFEID

        var trustDomain: String?
        if let organizationID = attempt.organizationID {
            trustDomain = try await OrgTrustDomain.query(on: req.db)
                .filter(\.$organizationID == organizationID).first()?.trustDomain
        }
        let identity = try GuestCertificatePolicy.identity(
            for: guest, agentID: agentID, placementGeneration: body.placementGeneration,
            registration: registration, organizationTrustDomain: trustDomain)
        guard let organizationID = attempt.organizationID else {
            throw GuestIdentityRefusal.organizationMismatch
        }

        let lifetime: ControlPlaneIntKey = attempt.kind == .vm ? .guestCertificateTTL : .guestSandboxCertificateTTL
        let started = ContinuousClock.now
        do {
            let issued = try await req.application.guestCertificateAuthority.issue(
                GuestCertificateOrder(
                    organizationID: organizationID, identity: identity, signingRequest: signingRequest,
                    lifetime: TimeInterval(req.controlPlaneConfiguration.int(lifetime))),
                on: req.db)
            Telemetry.recordGuestSignerRequest(
                .sign, organizationID: organizationID, result: .ok, elapsed: .now - started)
            return (body, identity, issued)
        } catch {
            Telemetry.recordGuestSignerRequest(
                .sign, organizationID: organizationID, result: GuestSignerResult(error), elapsed: .now - started)
            req.logger.error(
                "Could not sign a guest certificate",
                metadata: ["spiffeId": .string(identity.uri), "error": .string(String(reflecting: error))])
            throw GuestIdentityRefusal.signerUnavailable
        }
    }

    private static func guest(
        _ kind: GuestCertificatePolicy.GuestKind, id: UUID, on db: any Database
    ) async throws -> GuestCertificatePolicy.Guest? {
        switch kind {
        case .vm: try await VM.find(id, on: db).map(GuestCertificatePolicy.Guest.init)
        case .sandbox: try await Sandbox.find(id, on: db).map(GuestCertificatePolicy.Guest.init)
        }
    }

    /// The request, if its signature shows that the sender holds the private key
    /// and the key is on a curve that every SPIFFE client can verify. The subject
    /// and extensions it asks for are ignored by the signer.
    static func provenRequest(in der: Data) -> CertificateSigningRequest? {
        guard let request = try? CertificateSigningRequest(derEncoded: Array(der)),
            request.publicKey.isValidSignature(request.signature, for: request),
            P256.Signing.PublicKey(request.publicKey) != nil || P384.Signing.PublicKey(request.publicKey) != nil
        else { return nil }
        return request
    }

    /// The agent acts on the status alone: 403, 404 and 409 mean that it must
    /// withdraw the guest's certificate, anything else that it should keep it
    /// and try again.
    private static func answer(to refusal: GuestIdentityRefusal) -> Abort {
        switch refusal {
        case .guestNotFound, .notPlacedHere, .identityRevoked:
            Abort(.notFound, reason: unavailableReason)
        case .stalePlacement:
            Abort(.conflict, reason: "The guest has been placed again since this placement generation")
        case .notRunning:
            Abort(.conflict, reason: "The guest is not meant to be running")
        case .issuanceDisabled:
            Abort(.forbidden, reason: "Certificates are turned off for this guest")
        case .organizationMismatch:
            Abort(.forbidden, reason: "The guest's certificate name belongs to another organization")
        case .unknownAgent:
            Abort(.forbidden, reason: "No agent is registered for this identity")
        case .invalidRequest:
            Abort(
                .badRequest,
                reason: "The body must hold a placementGeneration and a certificateSigningRequest "
                    + "with a P-256 or P-384 key")
        default:
            Abort(.serviceUnavailable, reason: "The certificate could not be signed")
        }
    }

    // MARK: - Recording

    /// What is known about a request so far, for the record it ends in.
    private struct Attempt {
        let kind: GuestCertificatePolicy.GuestKind
        let guestID: String
        let started = ContinuousClock.now
        var caller = ""
        var agentID: UUID?
        var organizationID: UUID?
        var placementGeneration: Int64?
        var spiffeID: String?
        var expiresAt: Date?

        func count(_ refusal: GuestIdentityRefusal?) {
            Telemetry.recordGuestCertificate(
                kind: kind.rawValue, outcome: refusal?.rawValue ?? "issued", elapsed: .now - started)
        }

        /// Not the text that the agent sent, which could be anything.
        var guestKey: String {
            "\(kind.rawValue):\(UUID(uuidString: guestID)?.uuidString.lowercased() ?? "invalid")"
        }

        /// What makes one answer different from another.
        func outcome(_ refusal: GuestIdentityRefusal?) -> String {
            [refusal?.rawValue ?? "issued", placementGeneration.map(String.init) ?? "", spiffeID ?? ""]
                .joined(separator: "|")
        }
    }

    /// Every answer is counted and logged. The audit trail gets the ones that
    /// say something new about a guest.
    private func record(
        _ attempt: Attempt, refusal: GuestIdentityRefusal?, status: HTTPResponseStatus, req: Request
    ) async {
        attempt.count(refusal)

        let reason = refusal?.rawValue ?? "issued"
        var metadata = ["agentId": attempt.agentID?.uuidString ?? attempt.caller, "reason": reason]
        metadata["placementGeneration"] = attempt.placementGeneration.map(String.init)
        metadata["spiffeId"] = attempt.spiffeID
        metadata["expiresAt"] = attempt.expiresAt?.ISO8601Format()
        req.logger.log(
            level: refusal == nil ? .info : .warning,
            refusal == nil ? "Issued a guest certificate" : "Refused a guest certificate",
            metadata: metadata.mapValues { .string($0) }
                .merging(["strato.\(attempt.kind.rawValue).id": .string(attempt.guestID)]) { $1 })

        // A signer that can't be used and an agent that asks too often say nothing
        // about the guest, and would come once for every guest there is. They
        // don't count as an answer here either, so a guest that goes on as before
        // when they are over isn't news.
        guard refusal != .signerUnavailable, refusal != .rateLimited else { return }
        // A renewal repeats the last answer: same outcome, placement and name.
        let coordination = req.application.coordination
        let guest = attempt.guestKey, outcome = attempt.outcome(refusal)
        guard
            await coordination.isNewGuestCertificateOutcome(
                agentKey: attempt.caller, guest: guest, outcome: outcome)
        else { return }

        metadata["outcome"] = refusal == nil ? "issued" : "refused"
        metadata["correlationID"] = GuestIdentityAudit.correlationID(of: req)
        let isRecorded = await req.audit.record(
            AuditRecord(
                eventType: (refusal == nil ? AuditEventType.guestIdentityMinted : .guestIdentityRefused).rawValue,
                username: attempt.caller,
                organizationID: attempt.organizationID,
                method: req.method.rawValue,
                path: req.url.path,
                status: Int(status.code),
                resourceType: GuestIdentityAudit.resourceType(of: attempt.kind),
                resourceID: attempt.guestID,
                action: "mint_x509_svid",
                sourceIP: req.auditClientIP,
                metadata: metadata))
        if !isRecorded {
            await coordination.forgetGuestCertificateOutcome(
                agentKey: attempt.caller, guest: guest, outcome: outcome)
        }
    }
}
