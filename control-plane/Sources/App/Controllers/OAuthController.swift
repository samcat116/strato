import Fluent
import Foundation
import SQLKit
import Vapor

/// OAuth device authorization (RFC 8628) and outside issuer token exchange
/// (RFC 8693) endpoints, plus session management for the web frontend.
///
/// The `/oauth/*` routes are public (the polling client has no credentials
/// yet) and speak the standard OAuth wire format: form-encoded requests,
/// snake_case JSON responses, errors as HTTP 400 `{error, error_description}`.
/// The `/api/oauth/*` routes require a browser session like every other API
/// route.
struct OAuthController: RouteCollection {
    /// Device authorization requests expire after 15 minutes.
    static let deviceCodeLifetime: TimeInterval = 15 * 60
    /// Minimum seconds between polls of `/oauth/token` for one device code.
    static let pollInterval = 5

    func boot(routes: RoutesBuilder) throws {
        // The public handlers convert thrown OAuthErrors to the RFC error
        // shape here; Vapor's ErrorMiddleware would otherwise render them as
        // `{reason}` and drop the machine-readable `error` code the polling
        // CLI dispatches on.
        let oauth = routes.grouped("oauth")
        oauth.post("device_authorization") { req in
            try await Self.encodingOAuthErrors(req) { try await self.deviceAuthorization(req: $0) }
        }
        oauth.post("token") { req in
            try await Self.encodingOAuthErrors(req) { try await self.token(req: $0) }
        }
        oauth.post("revoke") { req in
            try await Self.encodingOAuthErrors(req) { try await self.revoke(req: $0) }
        }

        let api = routes.grouped("api", "oauth")
        api.group("device", ":userCode") { device in
            device.get(use: pendingDevice)
            device.post("approve", use: approveDevice)
            device.post("deny", use: denyDevice)
        }
        api.get("sessions", use: listSessions)
        api.delete("sessions", ":sessionID", use: revokeSession)
    }

    // MARK: - Public OAuth endpoints

    private static func encodingOAuthErrors<T: AsyncResponseEncodable>(
        _ req: Request,
        _ handler: (Request) async throws -> T
    ) async throws -> Response {
        do {
            return try await handler(req).encodeResponse(for: req)
        } catch let error as OAuthError {
            return try await error.encodeResponse(for: req)
        } catch let error as InvalidDPoPProof {
            return try await OAuthError.invalidDPoPProof(error.reason).encodeResponse(for: req)
        }
    }

    struct DeviceAuthorizationRequest: Content {
        let clientName: String?
        /// What the CLI is asking to be able to do (STR-115). A *request*, not
        /// a grant: the approving user sees it and may narrow it further, and
        /// nothing here can widen what their own bindings allow.
        let restriction: CredentialRestrictionPayload?

        enum CodingKeys: String, CodingKey {
            case clientName = "client_name"
            case restriction
        }

        init(clientName: String?, restriction: CredentialRestrictionPayload?) {
            self.clientName = clientName
            self.restriction = restriction
        }

        init(from decoder: any Decoder) throws {
            try decoder.rejectLegacyField("scope", throwing: LegacyCredentialScopeError.unsupported)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            clientName = try values.decodeIfPresent(String.self, forKey: .clientName)
            restriction = try values.decodeIfPresent(CredentialRestrictionPayload.self, forKey: .restriction)
        }
    }

    private enum LegacyCredentialScopeError: Error {
        case unsupported
    }

    func deviceAuthorization(req: Request) async throws -> DeviceAuthorizationResponse {
        // A client that shows its key here is the only one that can redeem the
        // code (draft-parecki-oauth-dpop-device-flow).
        let proof = try await DPoPProof.verifyIfPresent(req)
        let request: DeviceAuthorizationRequest
        do {
            request = try req.content.decode(DeviceAuthorizationRequest.self)
        } catch is LegacyCredentialScopeError {
            throw OAuthError.invalidRequest("OAuth scopes are no longer supported; use restriction")
        } catch {
            guard (req.body.data?.readableBytes ?? 0) == 0 else {
                throw OAuthError.invalidRequest("Malformed device authorization request")
            }
            request = DeviceAuthorizationRequest(clientName: nil, restriction: nil)
        }

        // The device-grant endpoint is unauthenticated by design (RFC 8628: the
        // CLI has no credentials yet), so there is no issuing credential to
        // narrow against — `.unrestricted` here means "bounded by whoever
        // approves", which is exactly right.
        let restriction: CredentialRestriction
        if let payload = request.restriction {
            do {
                restriction = try CredentialRestriction.resolve(payload, issuedUnder: .unrestricted)
            } catch let abort as AbortError {
                throw OAuthError.invalidScope(abort.reason)
            }
        } else {
            restriction = .unrestricted
        }

        // Opportunistic cleanup instead of a background sweep: pending rows
        // are only useful for 15 minutes, and this endpoint is rate-limited.
        try await DeviceAuthorization.query(on: req.db)
            .filter(\.$expiresAt < Date())
            .delete()

        let deviceCode = DeviceAuthorization.generateDeviceCode()
        var userCode = DeviceAuthorization.generateUserCode()
        // The user-code space is small (20^8); retry on the unlikely collision
        // with a live code.
        for _ in 0..<3 {
            let taken =
                try await DeviceAuthorization.query(on: req.db)
                .filter(\.$userCode == userCode)
                .count() > 0
            if !taken { break }
            userCode = DeviceAuthorization.generateUserCode()
        }

        let authorization = DeviceAuthorization(
            deviceCodeHash: DeviceAuthorization.hashCode(deviceCode),
            userCode: userCode,
            clientName: request.clientName ?? "Strato CLI",
            restriction: restriction,
            requestIP: req.trustedClientIP,
            expiresAt: Date().addingTimeInterval(Self.deviceCodeLifetime),
            interval: Self.pollInterval,
            dpopBinding: proof?.binding
        )
        try await authorization.save(on: req.db)

        let origin = Self.publicOrigin(configuration: req.controlPlaneConfiguration)
        return DeviceAuthorizationResponse(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationUri: "\(origin)/activate",
            verificationUriComplete: "\(origin)/activate?code=\(userCode)",
            expiresIn: Int(Self.deviceCodeLifetime),
            interval: Self.pollInterval
        )
    }

    /// The browser-facing origin for the verification URL. The frontend is a
    /// separate service, so this comes from configuration, not the request.
    static func publicOrigin(configuration: ControlPlaneConfiguration) -> String {
        let origin =
            configuration.explicitlyConfiguredString(.stratoPublicURL)
            ?? configuration.explicitlyConfiguredString(.webauthnRelyingPartyOrigin)
            ?? "http://localhost:3000"
        return origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }

    struct TokenRequest: Content {
        let grantType: String
        let deviceCode: String?
        let refreshToken: String?
        let subjectToken: String?
        let subjectTokenType: String?
        let serviceAccountID: UUID?
        let actorToken: String?
        let actorTokenType: String?
        let scope: String?
        let resource: String?
        let audience: String?
        let requestedTokenType: String?

        enum CodingKeys: String, CodingKey {
            case grantType = "grant_type"
            case deviceCode = "device_code"
            case refreshToken = "refresh_token"
            case subjectToken = "subject_token"
            case subjectTokenType = "subject_token_type"
            case serviceAccountID = "service_account_id"
            case actorToken = "actor_token"
            case actorTokenType = "actor_token_type"
            case scope, resource, audience
            case requestedTokenType = "requested_token_type"
        }
    }

    static let deviceCodeGrantType = "urn:ietf:params:oauth:grant-type:device_code"
    static let tokenExchangeGrantType = "urn:ietf:params:oauth:grant-type:token-exchange"
    static let jwtTokenType = "urn:ietf:params:oauth:token-type:jwt"
    static let idTokenType = "urn:ietf:params:oauth:token-type:id_token"
    static let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"

    func token(req: Request) async throws -> Response {
        guard let request = try? req.content.decode(TokenRequest.self) else {
            throw OAuthError.invalidRequest("Malformed token request")
        }

        let proof = try await DPoPProof.verifyIfPresent(req)

        switch request.grantType {
        case Self.deviceCodeGrantType:
            guard let deviceCode = request.deviceCode else {
                throw OAuthError.invalidRequest("device_code is required")
            }
            return try await redeemDeviceCode(deviceCode, proof: proof, req: req).encodeResponse(for: req)
        case "refresh_token":
            guard let refreshToken = request.refreshToken else {
                throw OAuthError.invalidRequest("refresh_token is required")
            }
            return try await refreshSession(refreshToken, proof: proof, req: req).encodeResponse(for: req)
        case Self.tokenExchangeGrantType:
            return try await exchangeOutsideToken(request, proof: proof, req: req).encodeResponse(for: req)
        default:
            throw OAuthError.unsupportedGrantType
        }
    }

    private func exchangeOutsideToken(
        _ request: TokenRequest, proof: DPoPProof?, req: Request
    ) async throws -> OutsideTokenExchangeResponse {
        guard request.actorToken == nil, request.actorTokenType == nil,
            request.scope == nil, request.resource == nil, request.audience == nil,
            request.requestedTokenType == nil || request.requestedTokenType == Self.accessTokenType
        else {
            throw OAuthError.invalidRequest("Unsupported token exchange parameter")
        }
        guard let accountID = request.serviceAccountID, let outsideToken = request.subjectToken,
            !outsideToken.isEmpty, [Self.jwtTokenType, Self.idTokenType].contains(request.subjectTokenType)
        else {
            throw OAuthError.invalidRequest(
                "service_account_id, subject_token, and a supported subject_token_type are required")
        }

        if let limit = await req.application.outsideOIDCExchangeRateLimiter?.hit(
            accountID: accountID, address: req.trustedClientIP ?? "unknown", request: req), limit.exceeded
        {
            Telemetry.outsideOIDCExchangeRefused(reason: "rate_limit")
            throw OAuthError.rateLimited(limit.resetAfter)
        }

        let verification = try await req.application.externalOIDCVerifier.verifyWithReason(
            token: outsideToken, accountID: accountID, on: req.db, logger: req.logger)
        let trustID: UUID
        switch verification {
        case .accepted(let id): trustID = id
        case .refused(let reason):
            Telemetry.outsideOIDCExchangeRefused(reason: reason)
            throw OAuthError.invalidGrant("Outside token was not accepted")
        }

        let token = ServiceAccountAccessToken.generate()
        let now = Date()
        let trust: (issuer: String, subject: String, projectID: UUID)
        do {
            trust = try await req.db.transaction { db in
                let sql = try db.requireSQL()
                // Match trust deletion's account-then-trust lock order.
                guard
                    let account = try await sql.raw(
                        "SELECT project_id FROM service_accounts WHERE id = \(bind: accountID) FOR UPDATE"
                    ).first()
                else { throw OAuthError.invalidGrant("Outside token was not accepted") }
                guard
                    let row = try await sql.raw(
                        """
                        SELECT issuer, subject FROM \(ident: ServiceAccountOIDCTrust.schema)
                        WHERE id = \(bind: trustID) AND service_account_id = \(bind: accountID)
                        FOR UPDATE
                        """
                    ).first()
                else { throw OAuthError.invalidGrant("Outside token was not accepted") }
                try await ServiceAccountAccessToken(
                    serviceAccountID: accountID, trustID: trustID,
                    tokenHash: ServiceAccountAccessToken.hash(token),
                    expiresAt: now.addingTimeInterval(ServiceAccountAccessToken.lifetime),
                    dpopBinding: proof?.binding
                ).save(on: db)
                try await sql.raw(
                    "UPDATE service_account_oidc_trusts SET last_used_at = \(bind: now) WHERE id = \(bind: trustID)"
                ).run()
                return (
                    issuer: try row.decode(column: "issuer", as: String.self),
                    subject: try row.decode(column: "subject", as: String.self),
                    projectID: try account.decode(column: "project_id", as: UUID.self)
                )
            }
        } catch let error as OAuthError {
            Telemetry.outsideOIDCExchangeRefused(reason: "trust_removed")
            throw error
        }
        await req.audit.record(
            AuditRecord(
                eventType: AuditEventType.oidcServiceAccountSignIn.rawValue,
                username: "service_account:\(accountID.uuidString)",
                organizationID: try? await CrossOrgBindingGate.rootOrganizationID(
                    of: IAMNode(type: .project, id: trust.projectID), on: req.db),
                method: req.method.rawValue, path: req.url.path,
                resourceType: "service-accounts", resourceID: accountID.uuidString,
                sourceIP: req.auditClientIP,
                metadata: [
                    "serviceAccountId": accountID.uuidString, "trustId": trustID.uuidString,
                    "issuer": trust.issuer, "subject": trust.subject,
                ]))
        return OutsideTokenExchangeResponse(
            accessToken: token, issuedTokenType: Self.accessTokenType,
            tokenType: proof == nil ? "Bearer" : "DPoP",
            expiresIn: Int(ServiceAccountAccessToken.lifetime))
    }

    /// Whether the client that sent `proof` is the one that `binding` names.
    /// Without a binding there is nothing to show.
    private func requireKey(of binding: DPoPBinding?, proof: DPoPProof?, req: Request) throws {
        guard let binding else { return }
        guard let proof else { throw InvalidDPoPProof("A DPoP proof is required") }
        try proof.require(
            binding, orServers: CrossOriginRequestMiddleware.trustedOrigins(req.controlPlaneConfiguration))
    }

    private func redeemDeviceCode(
        _ deviceCode: String, proof: DPoPProof?, req: Request
    ) async throws -> TokenResponse {
        guard let authorization = try await DeviceAuthorization.findByDeviceCode(deviceCode, on: req.db) else {
            throw OAuthError.invalidGrant("Unknown device code")
        }
        try requireKey(of: authorization.dpopBinding, proof: proof, req: req)

        if authorization.isExpired {
            throw OAuthError.expiredToken
        }

        // RFC 8628 §3.5: clients polling faster than `interval` get slow_down.
        let now = Date()
        if let lastPolled = authorization.lastPolledAt,
            now.timeIntervalSince(lastPolled) < Double(authorization.interval)
        {
            authorization.lastPolledAt = now
            try await authorization.save(on: req.db)
            throw OAuthError.slowDown
        }
        authorization.lastPolledAt = now

        switch DeviceAuthorization.Status(rawValue: authorization.status) {
        case .pending:
            try await authorization.save(on: req.db)
            throw OAuthError.authorizationPending
        case .denied:
            try await authorization.save(on: req.db)
            throw OAuthError.accessDenied
        case .redeemed, .none:
            try await authorization.save(on: req.db)
            throw OAuthError.invalidGrant("Device code already used")
        case .approved:
            break
        }

        guard let userID = authorization.$user.id else {
            throw OAuthError.invalidGrant("Approval is missing a user")
        }
        let authorizationID = try authorization.requireID()

        let accessToken = CLISession.generateAccessToken()
        let refreshToken = CLISession.generateRefreshToken()
        let session = CLISession(
            userID: userID,
            clientName: authorization.clientName,
            restriction: authorization.restriction,
            accessTokenHash: CLISession.hashToken(accessToken),
            accessTokenPrefix: String(accessToken.prefix(12)) + "...",
            accessTokenExpiresAt: Date().addingTimeInterval(CLISession.accessTokenLifetime),
            refreshTokenHash: CLISession.hashToken(refreshToken),
            refreshTokenExpiresAt: Date().addingTimeInterval(CLISession.refreshTokenLifetime),
            // RFC 9449 §5: a client may also show its key only now.
            dpopBinding: authorization.dpopBinding ?? proof?.binding
        )
        // Single redemption: consume the approval and create the session in
        // one transaction, guarded against a concurrent poll racing us — the
        // status check above was unguarded, so re-verify with a conditional
        // UPDATE (same consume pattern as the account-claim flow). 0 rows
        // means the other poll won and this one must not mint a session.
        try await req.db.transaction { db in
            let sql = try db.requireSQL()
            let consumed = try await sql.raw(
                """
                UPDATE oauth_device_authorizations
                SET status = \(bind: DeviceAuthorization.Status.redeemed.rawValue)
                WHERE id = \(bind: authorizationID) AND status = \(bind: DeviceAuthorization.Status.approved.rawValue)
                RETURNING id
                """
            ).all()
            guard !consumed.isEmpty else {
                throw OAuthError.invalidGrant("Device code already used")
            }
            try await session.save(on: db)
        }

        return TokenResponse(
            accessToken: accessToken,
            tokenType: session.tokenType,
            expiresIn: Int(CLISession.accessTokenLifetime),
            refreshToken: refreshToken
        )
    }

    /// What one refresh attempt decided, carried out of its transaction so a
    /// replay's revocation commits before the request reports the failure.
    private enum RefreshOutcome: Sendable {
        case rotated(TokenResponse)
        case rejected(String)
        case replayed(sessionID: UUID?)
    }

    private func refreshSession(
        _ refreshToken: String, proof: DPoPProof?, req: Request
    ) async throws -> TokenResponse {
        let hash = CLISession.hashToken(refreshToken)

        // Rotation is a read-check-write on one row, so it runs under that
        // row's lock: every decision below is made against the session as it
        // stands once no other refresh, replay or revocation can move it.
        // Without the lock two requests presenting the same refresh token could
        // both pass the checks and both report success, the later save
        // silently replacing the pair the earlier one had just handed out.
        let outcome = try await req.db.transaction { db -> RefreshOutcome in
            let sql = try db.requireSQL()
            // Lock the session this token names as either its current or its
            // rotated-out refresh token. A concurrent refresh of the same token
            // queues here; when the winner commits, PostgreSQL re-checks this
            // predicate against the rotated row, which still matches through
            // `previous_refresh_token_hash`, so the loser re-reads it below and
            // takes the replay branch instead of rotating a stale copy.
            try await sql.raw(
                """
                SELECT id FROM \(ident: CLISession.schema)
                WHERE refresh_token_hash = \(bind: hash) OR previous_refresh_token_hash = \(bind: hash)
                FOR UPDATE
                """
            ).run()

            if let session = try await CLISession.query(on: db)
                .filter(\.$refreshTokenHash == hash)
                .first()
            {
                guard !session.isRevoked, !session.isRefreshTokenExpired else {
                    return .rejected("Session revoked or expired")
                }
                try requireKey(of: session.dpopBinding, proof: proof, req: req)

                let (newAccessToken, newRefreshToken) = session.rotate()
                try await session.save(on: db)

                return .rotated(
                    TokenResponse(
                        accessToken: newAccessToken,
                        tokenType: session.tokenType,
                        expiresIn: Int(CLISession.accessTokenLifetime),
                        refreshToken: newRefreshToken
                    ))
            }

            // Replay of an already-rotated refresh token means the credential
            // leaked (or the client lost the rotation response); either way the
            // session can no longer be trusted. A concurrent duplicate of a
            // refresh that just won lands here too: only one request may
            // consume a refresh token, and a second presentation is reuse
            // whether or not the first had finished. The CLI serializes its
            // own refreshes, so a legitimate client never sends one.
            if let replayed = try await CLISession.query(on: db)
                .filter(\.$previousRefreshTokenHash == hash)
                .first(), !replayed.isRevoked
            {
                // Someone without the key can't use a leaked token, so it is no
                // reason to end the login. They must not be able to end it
                // either.
                try requireKey(of: replayed.dpopBinding, proof: proof, req: req)
                replayed.revokedAt = Date()
                try await replayed.save(on: db)
                return .replayed(sessionID: replayed.id)
            }

            return .rejected("Invalid refresh token")
        }

        switch outcome {
        case .rotated(let response):
            return response
        case .rejected(let reason):
            throw OAuthError.invalidGrant(reason)
        case .replayed(let sessionID):
            var metadata: Logger.Metadata = ["strato.session.kind": .string("oauth")]
            if let sessionID {
                metadata["strato.session.id"] = .string(sessionID.uuidString)
            }
            req.logger.warning(
                "Refresh token replay detected; revoking CLI session",
                metadata: metadata
            )
            throw OAuthError.invalidGrant("Invalid refresh token")
        }
    }

    struct RevokeRequest: Content {
        let token: String
    }

    /// RFC 7009: revoke by access or refresh token. 200 even for unknown
    /// tokens, so callers can't probe which tokens exist. The token of a login
    /// that is bound to a key takes a proof here too, or a leaked one would
    /// still be good for ending the login.
    func revoke(req: Request) async throws -> Response {
        guard let request = try? req.content.decode(RevokeRequest.self) else {
            return Response(status: .ok)
        }

        if request.token.hasPrefix("sat_") {
            let hash = ServiceAccountAccessToken.hash(request.token)
            let row = try await ServiceAccountAccessToken.query(on: req.db)
                .filter(\.$tokenHash == hash).first()
            if let binding = row?.dpopBinding {
                try requireKey(of: binding, proof: try await DPoPProof.verifyIfPresent(req), req: req)
            }
            try await ServiceAccountAccessToken.query(on: req.db)
                .filter(\.$tokenHash == hash).delete()
            let response = Response(status: .ok)
            response.headers.replaceOrAdd(name: "X-Strato-Service-Account-Revoke", value: "supported")
            return response
        }

        let hash = CLISession.hashToken(request.token)
        let session = try await CLISession.query(on: req.db)
            .group(.or) { Self.match(hash, in: $0) }
            .first()
        // The binding of a session never changes, so there is no race here.
        if let binding = session?.dpopBinding {
            try requireKey(of: binding, proof: try await DPoPProof.verifyIfPresent(req), req: req)
        }

        // One conditional UPDATE rather than find-then-save, so a refresh
        // racing this request can't slip between the lookup and the write. If
        // that refresh commits first, PostgreSQL re-checks this predicate on
        // the rotated row, where the refresh token the client presented is now
        // the previous one, so the revocation still lands. Presenting a
        // rotated-out refresh token is reuse, which the token endpoint answers
        // by revoking the session too.
        try await CLISession.query(on: req.db)
            .filter(\.$revokedAt == nil)
            .group(.or) { Self.match(hash, in: $0) }
            .set(\.$revokedAt, to: Date())
            .update()

        return Response(status: .ok)
    }

    private static func match(_ tokenHash: String, in group: QueryBuilder<CLISession>) {
        group.filter(\.$accessTokenHash == tokenHash)
        group.filter(\.$refreshTokenHash == tokenHash)
        group.filter(\.$previousRefreshTokenHash == tokenHash)
    }

    // MARK: - Session-authenticated approval endpoints

    private func pendingAuthorization(req: Request) async throws -> DeviceAuthorization {
        _ = try req.auth.require(User.self)
        guard let rawCode = req.parameters.get("userCode") else {
            throw Abort(.badRequest, reason: "Missing user code")
        }

        let userCode = DeviceAuthorization.normalizeUserCode(rawCode)
        guard
            let authorization = try await DeviceAuthorization.query(on: req.db)
                .filter(\.$userCode == userCode)
                .filter(\.$status == DeviceAuthorization.Status.pending.rawValue)
                .first(),
            !authorization.isExpired
        else {
            throw Abort(.notFound, reason: "Unknown or expired code")
        }

        return authorization
    }

    func pendingDevice(req: Request) async throws -> PendingDeviceAuthorizationResponse {
        let authorization = try await pendingAuthorization(req: req)
        return PendingDeviceAuthorizationResponse(
            userCode: authorization.userCode,
            clientName: authorization.clientName,
            restriction: CredentialRestrictionPayload(authorization.restriction),
            requestIP: authorization.requestIP,
            createdAt: authorization.createdAt,
            expiresAt: authorization.expiresAt
        )
    }

    /// An approval may carry a restriction of its own. The approving user is
    /// the only party in this flow who knows what the session is *for*, so this
    /// is where a CLI login stops being all-or-nothing: they can hand the CLI a
    /// session limited to one project, or to reads.
    struct ApproveDeviceRequest: Content {
        let restriction: CredentialRestrictionPayload?
    }

    func approveDevice(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let userID = try user.requireID()
        // The new login lives on by itself, so an API key or another CLI login
        // could outlast its own end by approving one.
        try req.requireBrowserSession(orRefuse: "A CLI login can only be approved in the browser")
        let authorization = try await pendingAuthorization(req: req)

        // The body is optional, but one that can't be read is refused: it may
        // hold a narrowing, and approving without it would grant too much.
        let approval =
            (req.body.data?.readableBytes ?? 0) == 0
            ? ApproveDeviceRequest(restriction: nil)
            : try req.content.decode(ApproveDeviceRequest.self)
        // Narrowing only: the approver may hand out less than the client
        // asked for, never more. An approval that tried to widen a requested
        // restriction would let a hostile client's phrasing — "just read
        // access, honestly" — end up meaning something else. Resolved before
        // the transition takes its row lock: the requested restriction only
        // changes in the winning approval, and any request that loses to it
        // is refused at the write boundary below.
        let narrowed: CredentialRestriction?
        if let payload = approval.restriction {
            narrowed = try CredentialRestriction.resolve(payload, issuedUnder: authorization.restriction)
        } else {
            narrowed = nil
        }

        try await Self.transitionPending(authorization, on: req.db) { pending in
            if let narrowed {
                pending.store(restriction: narrowed)
            }
            pending.status = DeviceAuthorization.Status.approved.rawValue
            pending.$user.id = userID
        }
        return .ok
    }

    func denyDevice(req: Request) async throws -> HTTPStatus {
        let authorization = try await pendingAuthorization(req: req)
        try await Self.transitionPending(authorization, on: req.db) { pending in
            pending.status = DeviceAuthorization.Status.denied.rawValue
        }
        return .ok
    }

    /// Moves a device authorization out of `pending` exactly once.
    ///
    /// `pendingAuthorization` reads without a lock, and the browser request
    /// that read it may be held up for any length of time before it writes.
    /// By then the authorization may have been approved, denied, redeemed or
    /// left to expire, and saving the stale copy would overwrite that: an
    /// approval landing after redemption would make the device code
    /// redeemable a second time. So the transition re-reads the row under its
    /// lock and applies `transition` only if it is still pending and
    /// unexpired; a request that lost gets the same 404 as a code that was
    /// never pending.
    private static func transitionPending(
        _ authorization: DeviceAuthorization,
        on db: any Database,
        _ transition: @escaping @Sendable (DeviceAuthorization) -> Void
    ) async throws {
        let authorizationID = try authorization.requireID()
        try await db.transaction { db in
            let sql = try db.requireSQL()
            try await sql.raw(
                "SELECT id FROM \(ident: DeviceAuthorization.schema) WHERE id = \(bind: authorizationID) FOR UPDATE"
            ).run()

            guard
                let current = try await DeviceAuthorization.find(authorizationID, on: db),
                current.status == DeviceAuthorization.Status.pending.rawValue,
                !current.isExpired
            else {
                throw Abort(.notFound, reason: "Unknown or expired code")
            }

            transition(current)
            try await current.save(on: db)
        }
    }

    // MARK: - Session management (Settings)

    func listSessions(req: Request) async throws -> [CLISessionResponse] {
        let user = try req.auth.require(User.self)

        let sessions = try await CLISession.query(on: req.db)
            .filter(\.$user.$id == user.requireID())
            .filter(\.$revokedAt == nil)
            .filter(\.$refreshTokenExpiresAt > Date())
            .sort(\.$createdAt, .descending)
            .all()

        return sessions.map { CLISessionResponse(from: $0) }
    }

    func revokeSession(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let sessionID = try req.requireUUIDParameter("sessionID", reason: "Invalid session ID")

        guard
            let session = try await CLISession.query(on: req.db)
                .filter(\.$id == sessionID)
                .filter(\.$user.$id == user.requireID())
                .first()
        else {
            throw Abort(.notFound)
        }

        session.revokedAt = Date()
        try await session.save(on: req.db)
        return .noContent
    }
}

// MARK: - OAuth error responses

/// RFC 6749 §5.2 / RFC 8628 §3.5 error codes, rendered as HTTP 400 with a
/// `{error, error_description}` JSON body (not Vapor's `{reason}` shape).
enum OAuthError: Error, AsyncResponseEncodable {
    case invalidRequest(String)
    case invalidGrant(String)
    case invalidScope(String)
    case unsupportedGrantType
    case authorizationPending
    case slowDown
    case accessDenied
    case expiredToken
    case invalidDPoPProof(String)
    case rateLimited(Int)

    var status: HTTPResponseStatus {
        if case .rateLimited = self { return .tooManyRequests }
        return .badRequest
    }

    var code: String {
        switch self {
        case .invalidRequest: return "invalid_request"
        case .invalidGrant: return "invalid_grant"
        case .invalidScope: return "invalid_scope"
        case .unsupportedGrantType: return "unsupported_grant_type"
        case .authorizationPending: return "authorization_pending"
        case .slowDown: return "slow_down"
        case .accessDenied: return "access_denied"
        case .expiredToken: return "expired_token"
        case .invalidDPoPProof: return DPoPProof.errorCode
        case .rateLimited: return "temporarily_unavailable"
        }
    }

    var reason: String {
        switch self {
        case .invalidRequest(let detail), .invalidGrant(let detail), .invalidScope(let detail),
            .invalidDPoPProof(let detail):
            return detail
        case .unsupportedGrantType:
            return "Unsupported grant type"
        case .authorizationPending:
            return "Authorization request is still pending"
        case .slowDown:
            return "Polling too frequently"
        case .accessDenied:
            return "The user denied the request"
        case .expiredToken:
            return "The device code has expired"
        case .rateLimited:
            return "Too many token exchange attempts"
        }
    }

    func encodeResponse(for request: Request) async throws -> Response {
        let body = OAuthErrorResponse(error: code, errorDescription: reason)
        let response = Response(status: status)
        try response.content.encode(body, as: .json)
        if case .rateLimited(let seconds) = self {
            response.headers.replaceOrAdd(name: "Retry-After", value: String(seconds))
        }
        return response
    }
}
