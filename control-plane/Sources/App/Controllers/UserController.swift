import Foundation
import Vapor
import Fluent
import SQLKit
import WebAuthn

struct UserController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let users = routes.grouped("api", "users")
        users.post("register", use: register)
        users.post(use: create)
        users.get(use: index)
        users.group(":userID") { user in
            user.get(use: show)
            user.put(use: update)
            user.delete(use: delete)
        }

        // Authentication routes
        let auth = routes.grouped("auth")
        auth.post("register", "begin", use: beginRegistration)
        auth.post("register", "finish", use: finishRegistration)
        auth.post("login", "begin", use: beginAuthentication)
        auth.post("login", "finish", use: finishAuthentication)
        auth.post("dbsc", "start", use: DeviceSessionMiddleware.start)
        auth.post("dbsc", "refresh", use: DeviceSessionMiddleware.refresh)
        auth.post("logout", use: logout)
        auth.get("session", use: getSession)

        // Public: the login page asks whether to offer account creation before
        // any session exists, alongside the SSO discovery routes.
        routes.grouped("api", "public").get("registration", use: registrationPolicy)

        // Passkey-claim flow for admin-created (invited) accounts. Public: gated
        // by a one-time claim token rather than a session.
        auth.get("claim", ":token", use: claimInfo)
        auth.post("claim", "begin", use: claimBegin)
        auth.post("claim", "finish", use: claimFinish)
    }

    // MARK: - User CRUD

    /// The user directory, scoped on `user:read` — the same shape as every
    /// other list endpoint. An admin sees everyone through the tier-1
    /// `platform-system-admin` policy; anyone else sees exactly themselves,
    /// through `platform-user-self`. Both are evaluator decisions, so they land
    /// in the decision log and a tier-2 guardrail binds them.
    /// Query params: limit/offset (optional) — select the page.
    func index(req: Request) async throws -> PagedResponse<User.Public> {
        let paging = try ListPaging.decode(from: req)
        let users = try await visibleUsers(req: req)
        return paging.page(users)
    }

    /// Every user the caller may read, by username, ready for slicing.
    ///
    /// Narrow, then decide (`UserDirectoryVisibility`): the query is confined
    /// to the records the caller could conceivably reach, and each one that
    /// survives is put to the evaluator in a single batched decision (#687).
    /// Before this the endpoint fetched every account in the installation and
    /// spent a full evaluation on each — a directory read that grew with the
    /// size of the whole platform for a caller who can only see themselves.
    func visibleUsers(req: Request) async throws -> [User.Public] {
        guard req.auth.has(User.self) else {
            throw Abort(.unauthorized)
        }

        let visibility = try await UserDirectoryVisibility.resolve(on: req)
        var query = User.query(on: req.db)
            .sort(\.$username)
            .sort(\.$id)
        if let candidates = visibility.candidateUserIDs {
            guard !candidates.isEmpty else { return [] }
            query = query.filter(\.$id ~~ candidates)
        }
        let users = try await query.all()

        let readable = try await visibility.readableUsers(among: users.compactMap(\.id), on: req)
        return users.filter { $0.id.map(readable.contains) ?? false }.map { $0.asPublic() }
    }

    func show(req: Request) async throws -> User.Public {
        guard req.auth.has(User.self) else {
            throw Abort(.unauthorized)
        }

        let userID = try req.requireUUIDParameter("userID", reason: "Invalid user ID")

        try await req.authorize("user:read", on: IAMNode(type: .user, id: userID))

        guard let user = try await User.find(userID, on: req.db) else {
            throw Abort(.notFound)
        }

        return user.asPublic()
    }

    /// Takes a transaction-scoped advisory lock covering the "does this
    /// installation have any users?" question, so everything that decides
    /// whether an account is the bootstrap account serializes: this endpoint
    /// and `App bootstrap`, across replicas.
    ///
    /// PostgreSQL-only: `pg_advisory_xact_lock` is held until the enclosing
    /// transaction ends (see `IPAMService.lockNetworkAllocations` for the same
    /// pattern). Unsupported database dialects fail rather than admitting a
    /// race. Registration is rare and rate-limited, so contention is negligible.
    static func lockRegistration(on db: Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(
            .singleton(.userRegistration), on: db)
    }

    /// Whether the login page should offer account creation, and whether doing
    /// so would bootstrap the installation. Public and unauthenticated — this
    /// is asked before any session exists.
    func registrationPolicy(req: Request) async throws -> RegistrationPolicyResponse {
        let bootstrapRequired = try await User.isFirstUser(on: req.db)
        return RegistrationPolicyResponse(
            selfRegistrationEnabled: req.registrationPolicy.allowsRegistration(
                bootstrapRequired: bootstrapRequired
            ),
            bootstrapRequired: bootstrapRequired
        )
    }

    func register(req: Request) async throws -> User.Public {
        let createUser = try req.content.decodeValidated(CreateUserRequest.self)

        // The bootstrap decision and the insert that invalidates it have to be
        // one atomic step. "No users exist" is a predicate over rows that do
        // not exist yet, so no row lock can hold it: two concurrent requests
        // could each read an empty table, each pass a *disabled* gate on the
        // bootstrap exemption, and each be saved as a system admin. Inside the
        // lock the loser re-reads a table that now contains the winner.
        let user = try await req.db.transaction { db -> User in
            try await Self.lockRegistration(on: db)

            // Check if this is the first user (should be system admin)
            let isFirstUser = try await User.isFirstUser(on: db)

            // Refuse before touching the account table when the operator has
            // closed self-registration: the conflict check below distinguishes
            // taken names from free ones, and an install that isn't accepting
            // sign-ups should not answer that question for an anonymous caller.
            // Bootstrap is exempt — see `RegistrationPolicy`.
            guard req.registrationPolicy.allowsRegistration(bootstrapRequired: isFirstUser) else {
                throw Abort(
                    .forbidden,
                    reason: "Self-registration is disabled. Ask an administrator to create your account."
                )
            }

            // Check if username or email already exists
            let existingUser = try await User.query(on: db)
                .group(.or) { group in
                    group.filter(\.$username == createUser.username)
                    group.filter(\.$email == createUser.email)
                }
                .first()

            if existingUser != nil {
                throw Abort(.conflict, reason: "Username or email already exists")
            }

            let user = User(
                username: createUser.username,
                email: createUser.email,
                displayName: createUser.displayName,
                isSystemAdmin: isFirstUser
            )

            try await user.save(on: db)
            return user
        }

        // Bind the account's first passkey enrollment to the browser session
        // that created it: /auth/register/begin only issues a challenge for
        // this user to this session (or to a session authenticated as the
        // user). Without this, anyone who knows the username could enroll
        // their own authenticator first and take the account over.
        req.session.data[Self.pendingEnrollmentUserKey] = try user.requireID().uuidString

        return user.asPublic()
    }

    /// Admin-only: create a `.local` user with no credential and mint a one-time
    /// passkey-claim token. Passkeys are device-bound, so the invitee finishes
    /// enrollment themselves via the returned claim link (`/auth/claim/*`).
    ///
    /// Unlike the rest of `user:*`, this has no record to name as its
    /// resource: the user does not exist yet, and a user has no container to
    /// check instead. So it is decided on the platform node.
    func create(req: Request) async throws -> AdminCreateUserResponse {
        let currentUser = try await req.requirePlatformAction(
            "platform:inviteUser", "System admin access required")

        let body = try req.content.decodeValidated(AdminCreateUserRequest.self)
        let username = body.username
        let email = body.email
        let displayName = body.displayName

        let isSystemAdmin = body.isSystemAdmin ?? false
        let createdByID = currentUser.id
        let rawToken = AccountClaimToken.generateToken()

        // Optional org assignment: a nil role is bare membership; otherwise the
        // request carries a canonical role id.
        let assignedOrgID = body.organizationId
        let assignedRoleID = body.role

        // Create the user, its claim token, and any org membership in one
        // transaction so the token row is visible the instant the user row is.
        // Otherwise a concurrent /auth/register/begin — which blocks invited
        // accounts by counting claim tokens — could slip through the gap
        // between commits and let someone attach their own passkey.
        let (user, claim) = try await req.db.transaction { db -> (User, AccountClaimToken) in
            let existingUser = try await User.query(on: db)
                .group(.or) { group in
                    group.filter(\.$username == username)
                    group.filter(\.$email == email)
                }
                .first()
            if existingUser != nil {
                throw Abort(.conflict, reason: "Username or email already exists")
            }

            if let orgID = assignedOrgID {
                guard try await Organization.find(orgID, on: db) != nil else {
                    throw Abort(.badRequest, reason: "Assigned organization not found")
                }
                if let assignedRoleID {
                    _ = try await MemberRoleResolver.resolve(
                        assignedRoleID,
                        scopeNode: IAMNode(type: .organization, id: orgID),
                        on: db)
                }
            }

            let user = User(
                username: username,
                email: email,
                displayName: displayName,
                isSystemAdmin: isSystemAdmin,
                source: .local
            )
            // Seed the current org so the invitee lands in it on claim rather
            // than on the self-onboarding path.
            user.currentOrganizationId = assignedOrgID
            try await user.save(on: db)

            let claim = AccountClaimToken(
                userID: try user.requireID(),
                tokenHash: AccountClaimToken.hashToken(rawToken),
                tokenPrefix: AccountClaimToken.extractPrefix(rawToken),
                expiresAt: Date().addingTimeInterval(Self.claimTokenTTL),
                createdByID: createdByID
            )
            try await claim.save(on: db)

            if let orgID = assignedOrgID {
                let membership = UserOrganization(
                    userID: try user.requireID(),
                    organizationID: orgID,
                    roleID: assignedRoleID
                )
                try await membership.save(on: db)

                if let assignedRoleID {
                    try await RoleBindingService.grant(
                        principalType: .user,
                        principalID: try user.requireID(),
                        roleID: assignedRoleID,
                        nodeType: .organization,
                        nodeID: orgID,
                        createdBy: createdByID,
                        on: db
                    )
                }
            }
            return (user, claim)
        }

        return AdminCreateUserResponse(
            user: user.asPublic(),
            claimToken: rawToken,
            claimUrl: Self.claimURL(for: rawToken, configuration: req.controlPlaneConfiguration),
            claimExpiresAt: claim.expiresAt
        )
    }

    func update(req: Request) async throws -> User.Public {
        guard req.auth.has(User.self) else {
            throw Abort(.unauthorized)
        }

        let userID = try req.requireUUIDParameter("userID", reason: "Invalid user ID")

        try await req.authorize("user:update", on: IAMNode(type: .user, id: userID))

        guard let user = try await User.find(userID, on: req.db) else {
            throw Abort(.notFound)
        }

        let updateUser = try req.content.decodeValidated(UpdateUserRequest.self)

        // SCIM-provisioned accounts are owned by the identity provider: the
        // next sync rewrites username/displayName/email from the IdP record, so
        // accepting an edit here would silently discard it.
        if user.scimProvisioned,
            updateUser.username != nil || updateUser.displayName != nil || updateUser.email != nil
        {
            throw Abort(
                .forbidden,
                reason: "This account is provisioned by your identity provider and cannot be edited here"
            )
        }

        if let username = updateUser.username {
            let normalized = username
            if normalized != user.username {
                try await requireUnusedIdentifier(
                    normalized, field: "username", excluding: userID, on: req.db)
                user.username = normalized
            }
        }

        if let displayName = updateUser.displayName {
            user.displayName = displayName
        }

        if let email = updateUser.email {
            let normalized = email
            if normalized != user.email {
                try await requireUnusedIdentifier(
                    normalized, field: "email", excluding: userID, on: req.db)
                user.email = normalized
            }
        }

        try await user.save(on: req.db)
        return user.asPublic()
    }

    /// Rejects a username/email already taken by a different account. Both are
    /// login identifiers (`/auth/login/begin` resolves users by username), so a
    /// duplicate would make one of the two accounts unreachable.
    private func requireUnusedIdentifier(
        _ value: String,
        field: String,
        excluding userID: UUID,
        on db: Database
    ) async throws {
        let query = User.query(on: db).filter(\.$id != userID)
        switch field {
        case "username": query.filter(\.$username == value)
        default: query.filter(\.$email == value)
        }
        if try await query.first() != nil {
            throw Abort(.conflict, reason: "That \(field) is already taken")
        }
    }

    func delete(req: Request) async throws -> HTTPStatus {
        guard req.auth.has(User.self) else {
            throw Abort(.unauthorized)
        }

        let userID = try req.requireUUIDParameter("userID", reason: "Invalid user ID")

        try await req.authorize("user:delete", on: IAMNode(type: .user, id: userID))

        guard let user = try await User.find(userID, on: req.db) else {
            throw Abort(.notFound)
        }

        try await req.db.transaction { db in
            // The refusal check runs inside the deletion transaction and locks
            // every volume the user created, because an attach commits through
            // `ResourceMutation.accept`'s `SELECT ... FOR UPDATE` on the same
            // row: an attach in flight either committed first and is counted
            // here, or waits out this transaction and lands after the user row
            // is gone — equivalent to attaching after the delete, which the
            // contract allows. Checked outside the transaction, an attach
            // could slip between the count and the delete and silently bypass
            // the documented attached-volume refusal.
            try await requireDeletableCreatorReferences(userID, on: db)

            // Mirror rows (memberships, group memberships, project members)
            // cascade with the user row; role bindings have no FK by design
            // and must be swept by principal — across every org, because a
            // departing user's bindings do not live only in their own org
            // (cross-org bindings, issue #485).
            try await RoleBindingService.revokeAll(principalType: .user, principalID: userID, on: db)

            // The pre-flight above and this delete are not one atomic step, so
            // a token minted in between still fires `scim_tokens`' RESTRICT.
            // Translate the database's refusal into the same answer the check
            // gives — the deleteProject pattern — instead of a 500.
            do {
                try await user.delete(on: db)
            } catch let error as any DatabaseError where error.isConstraintFailure {
                throw Abort(
                    .conflict,
                    reason: "Cannot delete user: resources they created still reference them. "
                        + "Delete those resources first.")
            }
        }
        return .noContent
    }

    /// Refuses a delete that live infrastructure or an accountable credential
    /// still hangs on (STR-297). Creator references are attribution and go
    /// null with the user (`MakeCreatorReferencesNullable`), so most created
    /// resources survive their creator untouched. Two cases stay a checked
    /// `409` naming the remedy:
    ///
    /// * a volume the user created that is *attached to a VM* — live storage
    ///   in active use should be dealt with deliberately, not have its
    ///   attribution silently dropped while a guest runs against it;
    /// * a SCIM token, whose FK is deliberately RESTRICT — a provisioning
    ///   credential is something its creator is accountable for, and the raw
    ///   constraint violation used to surface as a 500.
    ///
    /// Must run inside the deletion transaction. Two locks make the check
    /// unskippable rather than advisory:
    ///
    /// * **the user row first**, because every creator-reference INSERT takes
    ///   `FOR KEY SHARE` on it through the FK, which conflicts with
    ///   `FOR UPDATE`. A VM create minting an attached boot volume writes a
    ///   *new* row with `vm_id` and `created_by_id` already set, so no volume
    ///   lock can catch it — it either commits before this lock and is
    ///   scanned below, or waits out the transaction and fails its FK against
    ///   the deleted row;
    /// * **every volume the user created**, detached ones included, since
    ///   those are exactly the rows whose attachment state could otherwise
    ///   flip between this count and the delete — an attach commits through
    ///   `ResourceMutation.accept`'s `FOR UPDATE` on the same row.
    ///
    /// The SCIM count needs no lock of its own: a token minted concurrently
    /// now waits on the user-row lock, and the RESTRICT constraint plus the
    /// caller's `isConstraintFailure` translation backstop it regardless.
    private func requireDeletableCreatorReferences(_ userID: UUID, on db: Database) async throws {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "User deletion requires a SQL database")
        }
        _ = try await sql.raw(
            "SELECT id FROM \(ident: User.schema) WHERE id = \(bind: userID) FOR UPDATE"
        ).all(decodingColumn: "id", as: UUID.self)
        let volumeAttachments = try await sql.raw(
            """
            SELECT vm_id IS NOT NULL AS attached FROM volumes
            WHERE created_by_id = \(bind: userID)
            FOR UPDATE
            """
        ).all(decodingColumn: "attached", as: Bool.self)
        let attachedVolumes = volumeAttachments.count(where: { $0 })
        if attachedVolumes > 0 {
            let noun = attachedVolumes == 1 ? "volume" : "volumes"
            throw Abort(
                .conflict,
                reason: "Cannot delete user: \(attachedVolumes) \(noun) they created "
                    + "\(attachedVolumes == 1 ? "is" : "are") attached to a VM. "
                    + "Detach or delete those volumes first.")
        }

        let scimTokens = try await SCIMToken.query(on: db)
            .filter(\.$createdBy.$id == userID)
            .count()
        if scimTokens > 0 {
            let noun = scimTokens == 1 ? "token" : "tokens"
            throw Abort(
                .conflict,
                reason: "Cannot delete user: they created \(scimTokens) SCIM provisioning \(noun). "
                    + "Delete those tokens first.")
        }
    }

    // MARK: - WebAuthn Registration

    func beginRegistration(req: Request) async throws -> RegistrationBeginResponse {
        let beginRequest = try req.content.decode(RegistrationBeginRequest.self)

        let user = try await User.query(on: req.db)
            .filter(\.$username == beginRequest.username)
            .first()

        // This endpoint is public and finishRegistration logs in whoever the
        // challenge belongs to, so issuing a challenge here IS authorizing an
        // enrollment. Only two callers may proceed: a session authenticated as
        // this user (adding another passkey), or the unauthenticated browser
        // session that just created the account via /api/users/register (its
        // first enrollment). Unknown usernames fail with the same error so this
        // is not a username-enumeration oracle, and options.user.id (the
        // account UUID) is never handed to an unauthorized caller.
        guard
            let user,
            req.auth.get(User.self)?.id == user.id
                || req.session.data[Self.pendingEnrollmentUserKey] == user.id?.uuidString
        else {
            throw Abort(.forbidden, reason: "Passkey enrollment is not authorized for this account")
        }

        // Admin-created accounts must enroll their *first* passkey through the
        // claim invite flow (/auth/claim/*), which is gated by a one-time token.
        // Refuse to attach a credential to such an account through the open
        // self-registration endpoint — otherwise anyone knowing the username
        // could hijack a not-yet-activated invited account.
        //
        // Only an *unclaimed* token means "not yet activated". `claimFinish`
        // stamps `claimedAt` rather than deleting the row, so counting every
        // token would bar an invited user from ever adding a second passkey —
        // permanently, since this is the only enrollment endpoint. Once the
        // invite is spent the account has a credential, and the owner-session
        // gate below is what protects it.
        let hasUnclaimedInvite =
            try await AccountClaimToken.query(on: req.db)
            .filter(\.$user.$id == user.requireID())
            .filter(\.$claimedAt == nil)
            .count() > 0
        if hasUnclaimedInvite {
            throw Abort(.forbidden, reason: "This account must be activated using its invitation link")
        }

        // Get existing credentials to exclude
        try await user.$credentials.load(on: req.db)

        // This endpoint is public: finishRegistration logs in whoever the
        // challenge belongs to, so it may only ever perform the *first*
        // credential enrollment for a brand-new self-registered account. Once an
        // account already has a passkey, adding another is a privileged
        // operation that must be authenticated as the account owner — otherwise
        // anyone who knows the username (including a system admin's) could
        // enroll their own authenticator and take the account over.
        if !user.credentials.isEmpty {
            guard req.auth.get(User.self)?.id == user.id else {
                throw Abort(.forbidden, reason: "This account already has a passkey; sign in to add another")
            }
        }

        let excludeCredentials = user.credentials.map { credential in
            PublicKeyCredentialDescriptor(
                type: .publicKey,
                id: Array(credential.credentialID),
                transports: credential.transports.compactMap { transport in
                    PublicKeyCredentialDescriptor.AuthenticatorTransport(rawValue: transport)
                }
            )
        }

        let options = try await req.webAuthn.beginRegistration(for: user)

        // Store challenge
        try await req.webAuthn.storeChallenge(
            options.challenge.base64URLEncodedString().asString(),
            for: user.id,
            operation: "registration",
            on: req.db
        )

        return RegistrationBeginResponse(options: options, excludeCredentials: excludeCredentials)
    }

    func finishRegistration(req: Request) async throws -> RegistrationFinishResponse {
        let finishRequest = try req.content.decode(RegistrationFinishRequest.self)

        // Reject disabled accounts before finishRegistration persists the new
        // credential (and consumes the challenge) — a user disabled by an SSF
        // signal must not be able to add passkeys.
        if let challengeRecord = try await AuthenticationChallenge.query(on: req.db)
            .filter(\.$challenge == finishRequest.challenge)
            .first(),
            let challengeUserID = challengeRecord.userID,
            let challengeUser = try await User.find(challengeUserID, on: req.db)
        {
            try rejectDisabledAccount(challengeUser)
        }

        let credential = try await req.webAuthn.finishRegistration(
            challenge: finishRequest.challenge,
            credentialCreationData: finishRequest.response,
            transports: finishRequest.transports,
            on: req.db
        )

        // Load the user for this credential
        try await credential.$user.load(on: req.db)
        let user = credential.user

        // Accounts disabled by an SSF signal must not get a session; the
        // middleware only sees authenticated requests, so check here too.
        try rejectDisabledAccount(user)

        // Create session - log the user in automatically
        req.auth.login(user)
        // The one-shot enrollment grant from /api/users/register is spent; the
        // session is now authenticated, which is the only way to add more.
        req.session.data[Self.pendingEnrollmentUserKey] = nil
        req.stampSessionEpoch(for: user)
        await req.recordAuthEvent(.register, user: user)

        // If this is a system admin (first user), skip default organization setup
        // They'll create their organization through the onboarding flow
        if !user.isSystemAdmin {
            // Ensure user belongs to default organization
            try await ensureUserInDefaultOrganization(user: user, req: req)
        }

        return RegistrationFinishResponse(
            credentialID: credential.credentialID.base64EncodedString(),
            success: true,
            user: user.asPublic()
        )
    }

    // MARK: - Passkey Claim (admin-created accounts)

    /// Public: describe a claim token so the claim page can greet the invitee.
    /// Returns 404 for an unknown token; a known-but-unusable token is reported
    /// via the `valid`/`expired`/`alreadyClaimed` flags rather than an error.
    func claimInfo(req: Request) async throws -> ClaimInfoResponse {
        guard let token = req.parameters.get("token") else {
            throw Abort(.badRequest, reason: "Missing token")
        }
        guard let claim = try await AccountClaimToken.findByToken(token, on: req.db) else {
            throw Abort(.notFound, reason: "Invalid claim token")
        }

        return ClaimInfoResponse(
            username: claim.user.username,
            displayName: claim.user.displayName,
            valid: claim.isValid,
            alreadyClaimed: claim.claimedAt != nil,
            expired: claim.isExpired
        )
    }

    /// Public: begin the passkey ceremony for an invited account, authorized by
    /// the claim token instead of a session.
    func claimBegin(req: Request) async throws -> RegistrationBeginResponse {
        let beginRequest = try req.content.decode(ClaimBeginRequest.self)

        guard let claim = try await AccountClaimToken.findByToken(beginRequest.token, on: req.db) else {
            throw Abort(.notFound, reason: "Invalid claim token")
        }
        guard claim.isValid else {
            throw Abort(.gone, reason: "This invitation link has expired or was already used")
        }

        let user = claim.user
        try rejectDisabledAccount(user)

        try await user.$credentials.load(on: req.db)
        let excludeCredentials = user.credentials.map { credential in
            PublicKeyCredentialDescriptor(
                type: .publicKey,
                id: Array(credential.credentialID),
                transports: credential.transports.compactMap { transport in
                    PublicKeyCredentialDescriptor.AuthenticatorTransport(rawValue: transport)
                }
            )
        }

        let options = try await req.webAuthn.beginRegistration(for: user)

        // Store under a distinct operation so this invite-authorized challenge
        // can only be redeemed via /auth/claim/finish — never replayed through
        // the open /auth/register/finish path, which would skip the token check.
        try await req.webAuthn.storeChallenge(
            options.challenge.base64URLEncodedString().asString(),
            for: user.id,
            operation: Self.claimChallengeOperation,
            on: req.db
        )

        return RegistrationBeginResponse(options: options, excludeCredentials: excludeCredentials)
    }

    /// Public: finish the passkey ceremony for an invited account, consume the
    /// claim token, and log the user in.
    func claimFinish(req: Request) async throws -> RegistrationFinishResponse {
        let finishRequest = try req.content.decode(ClaimFinishRequest.self)

        guard let claim = try await AccountClaimToken.findByToken(finishRequest.token, on: req.db) else {
            throw Abort(.notFound, reason: "Invalid claim token")
        }
        guard claim.isValid else {
            throw Abort(.gone, reason: "This invitation link has expired or was already used")
        }

        // Block accounts disabled by an SSF signal before the challenge is
        // consumed and a credential persisted.
        try rejectDisabledAccount(claim.user)

        let tokenUserID = claim.$user.id
        let claimID = try claim.requireID()

        // The WebAuthn challenge carries its own target user, independent of the
        // token. Confirm they match BEFORE finishRegistration persists a
        // credential — otherwise a valid token for one account could attach a
        // passkey to a different account whose challenge was captured earlier.
        guard
            let challengeRecord = try await AuthenticationChallenge.query(on: req.db)
                .filter(\.$challenge == finishRequest.challenge)
                .filter(\.$operation == Self.claimChallengeOperation)
                .first(),
            challengeRecord.userID == tokenUserID
        else {
            throw Abort(.badRequest, reason: "Claim token does not match this registration")
        }

        // Enforce the WebAuthn challenge TTL before consuming the invite, so an
        // expired ceremony surfaces a clear error and leaves the (still-valid)
        // claim token usable. finishRegistration re-checks expiry as the
        // authoritative gate.
        if let expiresAt = challengeRecord.expiresAt, expiresAt <= Date() {
            throw Abort(.gone, reason: "This passkey request has expired — please restart setup")
        }

        // Consume the one-time token and enroll the credential in a single
        // transaction. The conditional update matches only while `claimed_at`
        // is still null, so two holders of the same invite finishing
        // concurrently can't both enroll — exactly one wins; the loser gets
        // 410. Wrapping both in a transaction means a failed enrollment (bad
        // response, challenge expired in the race window, credential
        // insert/delete error) rolls the consume back, leaving the invite
        // usable for a retry instead of stranding the account.
        let webAuthn = try req.webAuthn
        let challenge = finishRequest.challenge
        let response = finishRequest.response
        let transports = finishRequest.transports
        let operation = Self.claimChallengeOperation
        let credential = try await req.db.transaction { db -> UserCredential in
            guard let sql = db as? SQLDatabase else {
                throw Abort(.internalServerError, reason: "Unsupported database")
            }
            let consumed = try await sql.raw(
                """
                UPDATE account_claim_tokens SET claimed_at = \(bind: Date())
                WHERE id = \(bind: claimID) AND claimed_at IS NULL
                RETURNING id
                """
            ).all()
            guard !consumed.isEmpty else {
                throw Abort(.gone, reason: "This invitation link has expired or was already used")
            }

            let credential = try await webAuthn.finishRegistration(
                challenge: challenge,
                credentialCreationData: response,
                transports: transports,
                operation: operation,
                on: db
            )

            // Defense in depth: finishRegistration derives the user from the
            // challenge; a mismatch rolls the whole transaction back (no
            // credential, token un-consumed).
            guard credential.$user.id == tokenUserID else {
                throw Abort(.badRequest, reason: "Claim token does not match this registration")
            }
            return credential
        }

        try await credential.$user.load(on: req.db)
        let user = credential.user
        try rejectDisabledAccount(user)

        req.auth.login(user)
        req.stampSessionEpoch(for: user)
        await req.recordAuthEvent(.register, user: user)

        // Admin-created accounts are org-managed by the admin (via the member
        // UI), so — unlike self-registration — do NOT auto-join the default
        // org. If the admin already placed them in an org, make one current so
        // they land somewhere usable; never grant new membership here.
        if user.currentOrganizationId == nil,
            let membership = try await UserOrganization.query(on: req.db)
                .filter(\.$user.$id == user.requireID())
                .first()
        {
            user.currentOrganizationId = membership.$organization.id
            try await user.save(on: req.db)
        }

        return RegistrationFinishResponse(
            credentialID: credential.credentialID.base64EncodedString(),
            success: true,
            user: user.asPublic()
        )
    }

    // MARK: - WebAuthn Authentication

    func beginAuthentication(req: Request) async throws -> AuthenticationBeginResponse {
        let beginRequest = try req.content.decode(AuthenticationBeginRequest.self)

        // Keyed with the deployment decoy key so an unknown username yields a
        // stable, unguessable decoy credential instead of a 404, closing the
        // username-enumeration oracle (see WebAuthnService.beginAuthentication).
        let decoyKey = try await DecoyKeyService.getKey(from: req.application)

        let options = try await req.webAuthn.beginAuthentication(
            for: beginRequest.username,
            decoyKey: decoyKey,
            on: req.db
        )

        // Store challenge
        try await req.webAuthn.storeChallenge(
            options.challenge.base64URLEncodedString().asString(),
            operation: "authentication",
            on: req.db
        )

        return AuthenticationBeginResponse(options: options)
    }

    func finishAuthentication(req: Request) async throws -> AuthenticationFinishResponse {
        let finishRequest = try req.content.decode(AuthenticationFinishRequest.self)

        let user: User
        do {
            user = try await req.webAuthn.finishAuthentication(
                challenge: finishRequest.challenge,
                authenticationCredential: finishRequest.response,
                on: req.db
            )
        } catch {
            await req.recordAuthEvent(.loginFailed, metadata: ["error": "\(error)"])
            throw error
        }

        // Accounts disabled by an SSF signal must not get a session; the
        // middleware only sees authenticated requests, so check here too.
        if user.disabledAt != nil {
            await req.recordAuthEvent(
                .loginFailed, metadata: ["error": "account disabled", "username": user.username])
        }
        try rejectDisabledAccount(user)

        // Create session
        req.auth.login(user)
        req.stampSessionEpoch(for: user)
        await req.recordAuthEvent(.login, user: user)

        // Ensure user belongs to default organization (skip for system admins)
        if !user.isSystemAdmin {
            try await ensureUserInDefaultOrganization(user: user, req: req)
        }

        return AuthenticationFinishResponse(
            user: user.asPublic(),
            success: true
        )
    }

    // MARK: - Session Management

    func logout(req: Request) async throws -> LogoutResponse {
        let user = req.auth.get(User.self)

        // RP-initiated logout (OIDC): when this session was established via an
        // OIDC provider that advertises an end_session_endpoint, hand the
        // frontend the IdP's logout URL so it can end the IdP session too —
        // otherwise the next SSO login silently signs straight back in.
        // Computed before the session is destroyed, which drops the stored
        // provider reference and ID token.
        // Best-effort: a failed provider lookup (transient DB error) must not
        // abort logout — leaving the session and its stored ID token alive
        // would be worse than skipping the IdP redirect.
        var sloUrl: String?
        if req.storage[DeviceSessionMiddleware.LocalLogout.self] != true,
            let providerIDString = req.session.data["oidc_login_provider_id"],
            let providerID = UUID(uuidString: providerIDString),
            let provider = try? await OIDCProvider.find(providerID, on: req.db)
        {
            // post_logout_redirect_uri only works if registered at the IdP;
            // in production an unset BASE_URL means OIDC login never worked,
            // so the failed resolution (nil) can only occur for stale sessions.
            let postLogoutRedirectURI =
                (try? OIDCValidation.resolveBaseURL(
                    configured: req.controlPlaneConfiguration.string(.baseURL),
                    environment: req.application.environment
                )).map { "\($0)/login" }
            sloUrl = provider.getEndSessionURL(
                idTokenHint: req.session.data["oidc_login_id_token"],
                postLogoutRedirectURI: postLogoutRedirectURI
            )
        }

        req.auth.logout(User.self)
        // Destroy the whole session, not just the auth entry: it still holds
        // the OIDC ID token and provider reference, which must not outlive
        // the login they belong to.
        req.session.destroy()
        if let user {
            await req.recordAuthEvent(.logout, user: user)
        }
        return LogoutResponse(sloUrl: sloUrl)
    }

    func getSession(req: Request) async throws -> SessionResponse {
        let user = try req.auth.require(User.self)

        return SessionResponse(user: user.asPublic())
    }
}

// MARK: - DTOs

/// Logout result. `sloUrl` is the IdP's RP-initiated logout URL when the
/// session was OIDC-established and the provider supports it; the frontend
/// should navigate there to end the IdP session as well.
struct LogoutResponse: Content {
    let sloUrl: String?
}

struct CreateUserRequest: Content, ValidatedRequestBody {
    var username: String
    var email: String
    var displayName: String
    mutating func validate() throws {
        username = try UserController.validateUsername(username)
        email = try UserController.validateEmail(email)
        displayName = try UserController.validateDisplayName(displayName)
    }
}

struct UpdateUserRequest: Content, ValidatedRequestBody {
    var username: String?
    var displayName: String?
    var email: String?

    init(username: String? = nil, displayName: String? = nil, email: String? = nil) {
        self.username = username
        self.displayName = displayName
        self.email = email
    }
    mutating func validate() throws {
        if let username { self.username = try UserController.validateUsername(username) }
        if let email { self.email = try UserController.validateEmail(email) }
        if let displayName { self.displayName = try UserController.validateDisplayName(displayName) }
    }
}

struct AdminCreateUserRequest: Content, ValidatedRequestBody {
    var username: String
    var email: String
    var displayName: String
    let isSystemAdmin: Bool?
    /// Optional org to provision the invitee into up front. Without it the
    /// account is created unassigned and the admin manages membership later.
    let organizationId: UUID?
    /// Canonical org role id; nil means bare membership.
    let role: UUID?

    init(
        username: String,
        email: String,
        displayName: String,
        isSystemAdmin: Bool?,
        organizationId: UUID? = nil,
        role: UUID? = nil
    ) {
        self.username = username
        self.email = email
        self.displayName = displayName
        self.isSystemAdmin = isSystemAdmin
        self.organizationId = organizationId
        self.role = role
    }
    mutating func validate() throws {
        username = try UserController.validateUsername(username)
        email = try UserController.validateEmail(email)
        displayName = try UserController.validateDisplayName(displayName)
    }
}

/// Returned once when an admin creates a user. `claimToken` / `claimUrl` are
/// shown a single time so the admin can hand the invite to the new user.
struct AdminCreateUserResponse: Content {
    let user: User.Public
    let claimToken: String
    let claimUrl: String
    let claimExpiresAt: Date?
}

struct ClaimInfoResponse: Content {
    let username: String
    let displayName: String
    let valid: Bool
    let alreadyClaimed: Bool
    let expired: Bool
}

struct ClaimBeginRequest: Content {
    let token: String
}

struct ClaimFinishRequest: Content {
    let token: String
    let challenge: String
    let response: RegistrationCredential
    /// `getTransports()` from the client. Optional: older clients omit it.
    let transports: [String]?

    func encode(to encoder: Encoder) throws {
        // Decode-only, mirroring RegistrationFinishRequest: RegistrationCredential
        // is Decodable but not Encodable.
        throw EncodingError.invalidValue(
            response,
            EncodingError.Context(
                codingPath: encoder.codingPath,
                debugDescription: "ClaimFinishRequest should only be decoded, not encoded"))
    }

    private enum CodingKeys: String, CodingKey {
        case token, challenge, response, transports
    }
}

struct RegistrationBeginRequest: Content {
    let username: String
}

struct RegistrationBeginResponse: Content {
    let options: RegistrationOptions

    init(options: PublicKeyCredentialCreationOptions, excludeCredentials: [PublicKeyCredentialDescriptor] = []) {
        self.options = RegistrationOptions(options: options, excludeCredentials: excludeCredentials)
    }

    init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: [], debugDescription: "RegistrationBeginResponse should only be encoded, not decoded"))
    }
}

/// The creation options as swift-webauthn serializes them, plus
/// `excludeCredentials`.
///
/// `PublicKeyCredentialCreationOptions` has no `excludeCredentials` field, so
/// the library cannot emit one — but without it an authenticator that already
/// holds a passkey for this account silently enrolls a second one instead of
/// telling the user it is already registered. Encoding both into the same JSON
/// object is what gets the list to `navigator.credentials.create()`.
struct RegistrationOptions: Encodable {
    let options: PublicKeyCredentialCreationOptions
    let excludeCredentials: [PublicKeyCredentialDescriptor]

    func encode(to encoder: Encoder) throws {
        try options.encode(to: encoder)
        // Encoding into a keyed container at the same level merges these keys
        // with the ones the library just wrote.
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(excludeCredentials, forKey: .excludeCredentials)
    }

    private enum CodingKeys: String, CodingKey {
        case excludeCredentials
    }
}

struct RegistrationFinishRequest: Content {
    let challenge: String
    let response: RegistrationCredential
    /// `getTransports()` from the client. Optional: older clients omit it.
    let transports: [String]?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(challenge, forKey: .challenge)
        // RegistrationCredential is already Decodable but not Encodable
        // For our purposes, we only need to decode it from the client
        throw EncodingError.invalidValue(
            response,
            EncodingError.Context(
                codingPath: encoder.codingPath,
                debugDescription: "RegistrationFinishRequest should only be decoded, not encoded"))
    }

    private enum CodingKeys: String, CodingKey {
        case challenge, response, transports
    }
}

struct RegistrationFinishResponse: Content {
    let credentialID: String
    let success: Bool
    let user: User.Public?
}

struct AuthenticationBeginRequest: Content {
    let username: String?
}

struct AuthenticationBeginResponse: Content {
    let options: PublicKeyCredentialRequestOptions

    init(options: PublicKeyCredentialRequestOptions) {
        self.options = options
    }

    init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: [], debugDescription: "AuthenticationBeginResponse should only be encoded, not decoded"))
    }
}

struct AuthenticationFinishRequest: Content {
    let challenge: String
    let response: AuthenticationCredential

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(challenge, forKey: .challenge)
        // AuthenticationCredential is already Decodable but not Encodable
        // For our purposes, we only need to decode it from the client
        throw EncodingError.invalidValue(
            response,
            EncodingError.Context(
                codingPath: encoder.codingPath,
                debugDescription: "AuthenticationFinishRequest should only be decoded, not encoded"))
    }

    private enum CodingKeys: String, CodingKey {
        case challenge, response
    }
}

struct AuthenticationFinishResponse: Content {
    let user: User.Public
    let success: Bool
}

struct SessionResponse: Content {
    let user: User.Public
}

// MARK: - User Extensions

// MARK: - Helper Functions

extension UserController {
    /// How long a passkey-claim invite stays valid (7 days).
    static let claimTokenTTL: TimeInterval = 7 * 24 * 60 * 60

    /// Challenge namespace for the passkey-claim ceremony. Kept distinct from
    /// "registration" so a claim challenge can't be redeemed via the open
    /// self-registration finish endpoint, bypassing the one-time claim token.
    static let claimChallengeOperation = "claim"

    /// Session key binding a freshly self-registered account to the browser
    /// session that created it. Only that session may perform the account's
    /// first passkey enrollment via /auth/register/begin; cleared once the
    /// enrollment completes and the session is authenticated.
    static let pendingEnrollmentUserKey = "pending_enrollment_user_id"

    /// Characters allowed in a username. Kept conservative (and free of `@`,
    /// spaces, and path/URL punctuation) because the username is a login
    /// identifier that travels through URLs and the WebAuthn user entity.
    ///
    /// Not `private`: `BootstrapCommand` derives a username from an email
    /// address and must decide against the same set. A second copy there could
    /// silently strip characters this one had started accepting.
    static let usernameAllowedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    /// Trims and validates a username, returning the value to store.
    static func validateUsername(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...64).contains(Validate.length(trimmed)) else {
            throw Abort(.badRequest, reason: "Username must be between 3 and 64 characters")
        }
        guard trimmed.unicodeScalars.allSatisfy(usernameAllowedCharacters.contains) else {
            throw Abort(
                .badRequest,
                reason: "Username may only contain letters, numbers, dots, underscores and hyphens"
            )
        }
        return trimmed
    }

    static func validateDisplayName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(Validate.length(trimmed)) else {
            throw Abort(.badRequest, reason: "Display name must be between 1 and 128 characters")
        }
        return trimmed
    }

    /// Structural email check only — there is no verification flow, so this
    /// just rejects values that clearly aren't addresses (the field feeds
    /// notifications and the Gravatar lookup).
    static func validateEmail(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard Validate.length(trimmed) <= 254,
            parts.count == 2,
            !parts[0].isEmpty,
            parts[1].contains("."),
            !parts[1].hasPrefix("."),
            !parts[1].hasSuffix("."),
            !trimmed.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
            })
        else {
            throw Abort(.badRequest, reason: "Enter a valid email address")
        }
        return trimmed
    }

    /// Build the user-facing claim URL from the canonical browser origin. This
    /// mirrors the WebAuthn relying-party origin (which must match the browser
    /// URL), so the `/claim` page and the passkey ceremony share an origin. The
    /// frontend may still rebuild the link from `window.location.origin`.
    static func claimURL(for token: String, configuration: ControlPlaneConfiguration) -> String {
        let base = configuration.requiredString(.webauthnRelyingPartyOrigin)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(base)/claim?token=\(token)"
    }

    private func ensureUserInDefaultOrganization(user: User, req: Request) async throws {
        // Find or create default organization
        let defaultOrg = try await findOrCreateDefaultOrganization(req: req)

        // Check if user is already in the organization
        let existingMembership = try await UserOrganization.query(on: req.db)
            .filter(\.$user.$id == user.id!)
            .filter(\.$organization.$id == defaultOrg.id!)
            .first()

        if existingMembership == nil {
            // Add user to default organization as member
            let membership = UserOrganization(
                userID: user.id!,
                organizationID: defaultOrg.id!
            )
            try await membership.save(on: req.db)
        }

        // Set as current organization if user doesn't have one
        if user.currentOrganizationId == nil {
            user.currentOrganizationId = defaultOrg.id
            try await user.save(on: req.db)
        }
    }

    private func findOrCreateDefaultOrganization(req: Request) async throws -> Organization {
        // Try to find existing default organization
        if let existingOrg = try await Organization.query(on: req.db)
            .filter(\.$name == "Default Organization")
            .first()
        {
            return existingOrg
        }

        // Create default organization if it doesn't exist
        let defaultOrg = Organization(
            name: "Default Organization",
            description: "Default organization for all users"
        )
        try await defaultOrg.save(on: req.db)

        return defaultOrg
    }
}

extension User {
    struct Public: Content {
        let id: UUID?
        let username: String
        let email: String
        let displayName: String
        let createdAt: Date?
        let currentOrganizationId: UUID?
        let isSystemAdmin: Bool
        let source: UserSource
    }

    func asPublic() -> Public {
        return Public(
            id: self.id,
            username: self.username,
            email: self.email,
            displayName: self.displayName,
            createdAt: self.createdAt,
            currentOrganizationId: self.currentOrganizationId,
            isSystemAdmin: self.isSystemAdmin,
            source: self.source
        )
    }
}
