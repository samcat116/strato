import Fluent
import SQLKit
import Vapor
import JWT
import Crypto
import Foundation

struct OIDCController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let organizations = routes.grouped("api", "organizations", ":organizationID")
        let oidcRoutes = organizations.grouped("oidc-providers")

        // OIDC Provider management
        oidcRoutes.get(use: listProviders)
        oidcRoutes.post(use: createProvider)
        oidcRoutes.get(":providerID", use: getProvider)
        oidcRoutes.put(":providerID", use: updateProvider)
        oidcRoutes.delete(":providerID", use: deleteProvider)

        // OIDC Provider testing
        oidcRoutes.post(":providerID", "test", use: testProvider)

        // OIDC Authentication endpoints
        let authRoutes = routes.grouped("auth", "oidc", ":organizationID", ":providerID")
        authRoutes.get("authorize", use: initiateOIDCAuth)
        authRoutes.get("callback", use: handleOIDCCallback)

        // Public OIDC provider listing for login page
        let publicRoutes = routes.grouped("api", "public", "organizations", ":organizationID")
        publicRoutes.get("oidc-providers", use: listPublicProviders)

        // Public SSO discovery for the login page: resolve an organization
        // name to its enabled providers without knowing the org UUID.
        routes.grouped("api", "public", "sso").get("lookup", use: lookupSSOProviders)
    }

    // MARK: - Provider Management

    func listProviders(req: Request) async throws -> [OIDCProviderResponse] {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Verify user has access to this organization
        try await verifyOrganizationAccess(req: req, organizationID: organizationID)

        let providers = try await OIDCProvider.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .all()

        // Claim mappings are authorization configuration; only admins see them.
        let isAdmin = try await isOrganizationAdmin(req: req, organizationID: organizationID)
        return providers.map { OIDCProviderResponse(from: $0, includeClaimMappings: isAdmin) }
    }

    func createProvider(req: Request) async throws -> OIDCProviderResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Verify user has admin access to this organization
        try await verifyOrganizationAdminAccess(req: req, organizationID: organizationID)

        let createRequest = try req.content.decode(CreateOIDCProviderRequest.self)

        // Validate the provider configuration
        try await validateProviderConfiguration(createRequest, on: req.db, organizationID: organizationID)

        // Validate URL fields
        try OIDCValidation.validateURLFields(request: createRequest)

        // Validate claim-mapping configuration
        try await validateClaimMappingConfig(
            defaultRoleID: createRequest.defaultRoleID,
            groupMappings: createRequest.groupMappings,
            adminClaimValues: createRequest.adminClaimValues,
            roleMappings: createRequest.roleMappings,
            organizationID: organizationID,
            on: req.db
        )

        let provider = OIDCProvider(
            organizationID: organizationID,
            name: createRequest.name,
            clientID: createRequest.clientID,
            clientSecret: try req.secretsEncryption.encrypt(createRequest.clientSecret),
            discoveryURL: createRequest.discoveryURL,
            authorizationEndpoint: createRequest.authorizationEndpoint,
            tokenEndpoint: createRequest.tokenEndpoint,
            userinfoEndpoint: createRequest.userinfoEndpoint,
            jwksURI: createRequest.jwksURI,
            endSessionEndpoint: createRequest.endSessionEndpoint,
            scopes: createRequest.scopes ?? ["openid", "profile", "email"],
            enabled: createRequest.enabled ?? true,
            useNonce: createRequest.useNonce ?? true,
            groupsClaim: normalizedGroupsClaim(createRequest.groupsClaim),
            groupMappings: createRequest.groupMappings ?? [],
            adminClaimValues: createRequest.adminClaimValues ?? [],
            roleMappings: createRequest.roleMappings ?? [],
            defaultRoleID: createRequest.defaultRoleID
        )

        try await requireRoleAdministration(for: provider, req: req)

        // discoveryChanged is false here: omission-clearing exists to purge
        // endpoints left over from a *previous* IdP configuration, and at
        // create time every stored value came from this very request — an
        // explicitly supplied optional endpoint (e.g. a manual logout URL for
        // an IdP whose metadata omits end_session_endpoint) must survive the
        // initial discovery fetch.
        if let discoveryURL = createRequest.discoveryURL, !discoveryURL.isEmpty,
            let discovery = try await discover(url: discoveryURL, refusingMismatch: true, on: req)
        {
            applyDiscoveredConfiguration(discovery, to: provider, discoveryChanged: false)
        }

        try await req.db.transaction { db in
            // Checked again under a lock: two identical requests can both pass
            // the check above.
            guard try await Organization.lockRow(organizationID, on: db) else {
                throw Abort(.notFound, reason: "Organization not found")
            }
            try await requireUnusedName(createRequest.name, organizationID: organizationID, on: db)
            try await keepRoles(createRequest.defaultRoleID, createRequest.roleMappings, on: db)
            try await GroupManager.requirePeopleOnly(in: provider.managedGroupIDs, on: db)
            try await provider.save(on: db)
        }

        return OIDCProviderResponse(from: provider)
    }

    func getProvider(req: Request) async throws -> OIDCProviderResponse {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        try await verifyOrganizationAccess(req: req, organizationID: organizationID)

        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found")
        }

        // Claim mappings are authorization configuration; only admins see them.
        let isAdmin = try await isOrganizationAdmin(req: req, organizationID: organizationID)
        return OIDCProviderResponse(from: provider, includeClaimMappings: isAdmin)
    }

    func updateProvider(req: Request) async throws -> OIDCProviderResponse {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        try await verifyOrganizationAdminAccess(req: req, organizationID: organizationID)

        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found")
        }

        let updateRequest = try req.content.decode(UpdateOIDCProviderRequest.self)
        try await requireRoleAdministration(for: provider, req: req)

        if let name = updateRequest.name { provider.name = name }
        if let clientID = updateRequest.clientID { provider.clientID = clientID }
        if let clientSecret = updateRequest.clientSecret {
            provider.clientSecret = try req.secretsEncryption.encrypt(clientSecret)
        }
        // Optional URL fields: omitted keeps the stored value, an empty string
        // clears it. Without a clear path, a provider switched from discovery
        // to manual config would keep resending the stale discovery URL and
        // overwrite the manual endpoints on every subsequent edit.
        func applyOptionalURL(_ value: String?, to keyPath: ReferenceWritableKeyPath<OIDCProvider, String?>) {
            guard let value else { return }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            provider[keyPath: keyPath] = trimmed.isEmpty ? nil : trimmed
        }
        // Captured before the update lands so the refresh below can tell a
        // same-value resubmit (the edit form always sends every URL field)
        // from a real change.
        let previousDiscoveryURL = provider.discoveryURL
        let previousUserinfoEndpoint = provider.userinfoEndpoint
        let previousEndSessionEndpoint = provider.endSessionEndpoint
        applyOptionalURL(updateRequest.discoveryURL, to: \.discoveryURL)
        applyOptionalURL(updateRequest.authorizationEndpoint, to: \.authorizationEndpoint)
        applyOptionalURL(updateRequest.tokenEndpoint, to: \.tokenEndpoint)
        applyOptionalURL(updateRequest.userinfoEndpoint, to: \.userinfoEndpoint)
        applyOptionalURL(updateRequest.jwksURI, to: \.jwksURI)
        applyOptionalURL(updateRequest.endSessionEndpoint, to: \.endSessionEndpoint)

        // Clear the stored issuer only when discovery is being *removed* (switching
        // to manual endpoints, possibly a different issuer) — a lingering discovered
        // issuer would reject the new manual issuer's tokens. When a discovery URL
        // is kept or rotated, leave the existing issuer in place: the refresh below
        // overwrites it on success, and on a transient fetch failure the provider
        // keeps its prior endpoints AND issuer (a consistent old-config state)
        // rather than silently disabling the iss check.
        if (provider.discoveryURL ?? "").isEmpty {
            provider.issuer = nil
            // They belong to the discovered token endpoint, not to the manual one.
            provider.tokenEndpointAuthMethodsArray = nil
        }
        if let scopes = updateRequest.scopes { provider.setScopesArray(scopes) }
        if let enabled = updateRequest.enabled { provider.enabled = enabled }
        if let useNonce = updateRequest.useNonce { provider.useNonce = useNonce }

        try await validateClaimMappingConfig(
            defaultRoleID: updateRequest.defaultRoleID,
            groupMappings: updateRequest.groupMappings,
            adminClaimValues: updateRequest.adminClaimValues,
            roleMappings: updateRequest.roleMappings,
            organizationID: organizationID,
            on: req.db
        )
        // An empty string clears the groups claim (disables mapping).
        if let groupsClaim = updateRequest.groupsClaim {
            provider.groupsClaim = normalizedGroupsClaim(groupsClaim)
        }
        if let groupMappings = updateRequest.groupMappings { provider.setGroupMappingsArray(groupMappings) }
        if let adminClaimValues = updateRequest.adminClaimValues {
            provider.setAdminClaimValuesArray(adminClaimValues)
        }
        if let roleMappings = updateRequest.roleMappings { provider.setRoleMappingsArray(roleMappings) }
        if updateRequest.updatesDefaultRoleID { provider.defaultRoleID = updateRequest.defaultRoleID }

        // Same HTTPS validation the create path applies — the login flow posts
        // the client secret to the stored token endpoint, so an edit must not
        // be able to point it at an http:// or malformed URL.
        try OIDCValidation.validateURLFields(provider: provider)

        // The resulting configuration must still be loginable: either a
        // discovery URL, or the full manual endpoint set.
        let hasDiscovery = !(provider.discoveryURL ?? "").isEmpty
        guard hasDiscovery || provider.hasRequiredEndpoints() else {
            throw Abort(
                .badRequest,
                reason:
                    "Provider must keep either a discovery URL or all of authorization endpoint, token endpoint, and JWKS URI"
            )
        }

        try await requireRoleAdministration(for: provider, req: req)

        // Mirror creation: when a discovery URL is (re)submitted, refresh the
        // stored endpoints from its document. Without this, rotating to a new
        // issuer saves fine but logins keep using the previous issuer's
        // endpoints.
        let discoveryChanged = provider.discoveryURL != previousDiscoveryURL
        if let discoveryURL = provider.discoveryURL, updateRequest.discoveryURL != nil,
            let discovery = try await discover(url: discoveryURL, refusingMismatch: discoveryChanged, on: req)
        {
            // A field this request set to a NEW non-empty value is an explicit
            // manual fallback and survives metadata omission; an unchanged
            // resubmitted form value is not explicit, so a discovery change
            // still purges it (it may belong to the previous IdP).
            applyDiscoveredConfiguration(
                discovery, to: provider, discoveryChanged: discoveryChanged,
                explicitUserinfoEndpoint: provider.userinfoEndpoint != nil
                    && provider.userinfoEndpoint != previousUserinfoEndpoint,
                explicitEndSessionEndpoint: provider.endSessionEndpoint != nil
                    && provider.endSessionEndpoint != previousEndSessionEndpoint)
        }

        try await req.db.transaction { db in
            try await keepRoles(updateRequest.defaultRoleID, updateRequest.roleMappings, on: db)
            try await GroupManager.requirePeopleOnly(in: provider.managedGroupIDs, on: db)
            try await provider.save(on: db)
        }

        return OIDCProviderResponse(from: provider)
    }

    func deleteProvider(req: Request) async throws -> HTTPStatus {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        try await verifyOrganizationAdminAccess(req: req, organizationID: organizationID)

        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found")
        }

        // Check if any users are linked to this provider
        let linkedUserCount = try await User.query(on: req.db)
            .filter(\.$oidcProvider.$id == providerID)
            .count()

        if linkedUserCount > 0 {
            throw Abort(
                .badRequest, reason: "Cannot delete provider: \(linkedUserCount) users are linked to this provider")
        }

        try await provider.delete(on: req.db)

        return .noContent
    }

    // MARK: - Provider Testing

    func testProvider(req: Request) async throws -> OIDCProviderTestResponse {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        try await verifyOrganizationAdminAccess(req: req, organizationID: organizationID)

        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found")
        }

        // Test the provider configuration by attempting to fetch discovery document
        if let discoveryURL = provider.discoveryURL, !discoveryURL.isEmpty {
            do {
                let discovery = try await fetchDiscoveryDocument(url: discoveryURL, on: req)
                // Discovered values get the same HTTPS validation as manual
                // ones before anything is stored or reported valid.
                try OIDCValidation.validateIssuer(of: discovery, fetchedFrom: discoveryURL)
                try OIDCValidation.validateDiscoveredEndpoints(discovery)
                // Persist the discovered endpoints: the login flow builds its
                // redirect from the STORED fields, so a passing test must
                // leave them usable. This also heals providers whose create-
                // time discovery fetch failed non-fatally and stored nothing.
                applyDiscoveredConfiguration(discovery, to: provider, discoveryChanged: false)
                try await provider.save(on: req.db)
                return OIDCProviderTestResponse(valid: true, message: "Provider configuration is valid")
            } catch let abort as AbortError {
                return OIDCProviderTestResponse(
                    valid: false, message: "Provider configuration test failed: \(abort.reason)")
            } catch {
                return OIDCProviderTestResponse(
                    valid: false, message: "Provider configuration test failed: \(error.localizedDescription)")
            }
        }

        // If no discovery URL, check that required endpoints are configured
        if provider.hasRequiredEndpoints() {
            return OIDCProviderTestResponse(valid: true, message: "Provider endpoints are configured")
        }
        return OIDCProviderTestResponse(
            valid: false,
            message:
                "Provider configuration is incomplete: authorization endpoint, token endpoint, and JWKS URI are required"
        )
    }

    // MARK: - Public Provider Listing

    func listPublicProviders(req: Request) async throws -> [OIDCProviderPublicResponse] {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let providers = try await OIDCProvider.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$enabled == true)
            .all()

        return providers.map { OIDCProviderPublicResponse(from: $0) }
    }

    func lookupSSOProviders(req: Request) async throws -> SSOLookupResponse {
        guard
            let rawName = req.query[String.self, at: "organization"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawName.isEmpty
        else {
            throw Abort(.badRequest, reason: "Missing 'organization' query parameter")
        }

        // Case-insensitive name match. Exact match first, then a fallback scan
        // (org counts are small, so the scan is cheap).
        var organization = try await Organization.query(on: req.db)
            .filter(\.$name == rawName)
            .first()
        if organization == nil {
            let sql = try req.db.requireSQL()
            // Case-insensitive fallback done in SQL (LOWER) with LIMIT 2 —
            // enough to detect ambiguity without scanning the org table on a
            // public, unauthenticated endpoint. Ambiguous matches (org names
            // differing only by case) must not route the user to an arbitrary
            // tenant's IdP — exact casing is required in that situation.
            let rows = try await sql.select()
                .column("id")
                .from(Organization.schema)
                .where(SQLFunction("LOWER", args: SQLColumn("name")), .equal, SQLBind(rawName.lowercased()))
                .limit(2)
                .all()
            if rows.count == 1 {
                let id = try rows[0].decode(column: "id", as: UUID.self)
                organization = try await Organization.find(id, on: req.db)
            }
        }

        guard let organization, let organizationID = organization.id else {
            return SSOLookupResponse(organizationID: nil, providers: [])
        }

        let providers = try await OIDCProvider.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$enabled == true)
            .all()

        // Indistinguishable from an unknown org so the endpoint doesn't
        // confirm which organization names exist.
        guard !providers.isEmpty else {
            return SSOLookupResponse(organizationID: nil, providers: [])
        }

        return SSOLookupResponse(
            organizationID: organizationID,
            providers: providers.map { OIDCProviderPublicResponse(from: $0) }
        )
    }

    // MARK: - Authentication Flow

    func initiateOIDCAuth(req: Request) async throws -> Response {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        // Fetch the OIDC provider
        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .filter(\.$enabled == true)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found or disabled")
        }

        // Generate state and nonce for security, and a PKCE verifier (RFC
        // 7636) binding the authorization code to this session. S256 is sent
        // unconditionally: authorization servers ignore unknown parameters,
        // so providers without PKCE support are unaffected, and those with it
        // get code-interception protection.
        let state = UUID().uuidString
        // Only mint a nonce for providers that echo it back. When disabled we
        // send none and store none, so the callback's nonce check is skipped
        // (see `OIDCProvider.useNonce`; e.g. Discord never returns the nonce).
        let nonce = provider.useNonce ? UUID().uuidString : nil
        let codeVerifier = OIDCValidation.generateCodeVerifier()

        // Store state, nonce, and PKCE verifier in session for the callback.
        // Assign the nonce unconditionally: a nil nonce (useNonce == false) must
        // CLEAR any stale nonce a prior abandoned nonce-requiring login left in
        // this same session, otherwise the callback would validate this
        // nonce-less flow against it and reject a valid token.
        req.session.data["oidc_state"] = state
        req.session.data["oidc_nonce"] = nonce
        req.session.data["oidc_code_verifier"] = codeVerifier
        req.session.data["oidc_provider_id"] = providerID.uuidString
        req.session.data["oidc_organization_id"] = organizationID.uuidString

        // Build redirect URI
        let redirectURI = try oidcRedirectURI(
            organizationID: organizationID, providerID: providerID, on: req)

        // Generate authorization URL
        guard
            let authURL = provider.getAuthorizationURL(
                redirectURI: redirectURI,
                state: state,
                nonce: nonce,
                codeChallenge: OIDCValidation.codeChallengeS256(for: codeVerifier),
                codeChallengeMethod: "S256"
            )
        else {
            throw Abort(.internalServerError, reason: "Failed to generate authorization URL")
        }

        return Response(status: .seeOther, headers: HTTPHeaders([("Location", authURL)]))
    }

    func handleOIDCCallback(req: Request) async throws -> Response {
        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization or provider ID")
        let providerID = try req.requireUUIDParameter("providerID", reason: "Invalid organization or provider ID")

        // The state ties this callback to the sign-in this browser started, for
        // CSRF protection, and the provider and organization must be the ones it
        // started with. Each state works once, so going back to the identity
        // provider's page and signing in there again brings a used one. A person
        // is looking at this response: send them where they can start over. The
        // login page forwards anyone who is still signed in to the dashboard.
        guard let state = req.query[String.self, at: "state"],
            let sessionState = req.session.data["oidc_state"], state == sessionState,
            req.session.data["oidc_provider_id"] == providerID.uuidString,
            req.session.data["oidc_organization_id"] == organizationID.uuidString
        else {
            req.logger.info("Refusing an OIDC callback that matches no pending sign-in")
            return loginRedirect(error: "oidc_expired")
        }

        // Fetch the OIDC provider
        guard
            let provider = try await OIDCProvider.query(on: req.db)
                .filter(\.$id == providerID)
                .filter(\.$organization.$id == organizationID)
                .filter(\.$enabled == true)
                .with(\.$organization)
                .first()
        else {
            throw Abort(.notFound, reason: "OIDC provider not found")
        }

        do {
            // Without a code the provider refused, such as when the person
            // declined there, and `error` says why (RFC 6749, section 4.1.2.1).
            guard let code = req.query[String.self, at: "code"] else {
                let error = req.query[String.self, at: "error"].map { String($0.prefix(100)) }
                throw Abort(.badRequest, reason: "The identity provider sent no code: \(error ?? "no error given")")
            }

            // Exchange authorization code for tokens. The PKCE verifier is
            // optional only to tolerate flows initiated before a deploy that
            // introduced PKCE: such flows sent no code_challenge, so sending
            // no code_verifier is the matching (and only valid) behavior.
            let tokenResponse = try await exchangeCodeForTokens(
                provider: provider,
                code: code,
                codeVerifier: req.session.data["oidc_code_verifier"],
                organizationID: organizationID,
                providerID: providerID,
                on: req
            )

            // Extract user information from ID token or userinfo endpoint
            let userInfo = try await extractUserInfo(
                tokenResponse: tokenResponse,
                provider: provider,
                nonce: req.session.data["oidc_nonce"],
                on: req
            )

            // Resolve the user and converge identity/authz state with the
            // token's claims (issue #363).
            let identity = OIDCIdentityService(db: req.db, logger: req.logger)

            let user = try await identity.resolveUser(
                userInfo: userInfo,
                provider: provider,
                organization: provider.organization,
                groupValues: userInfo.groupValues
            )

            // Clean up session data
            req.session.data["oidc_state"] = nil
            req.session.data["oidc_nonce"] = nil
            req.session.data["oidc_code_verifier"] = nil
            req.session.data["oidc_provider_id"] = nil
            req.session.data["oidc_organization_id"] = nil

            // Accounts disabled by an SSF signal must not get a session; the
            // middleware only sees authenticated requests, so check here too.
            // Thrown into the catch below, which records the failed login.
            // SCIM-deactivated users are denied the same way.
            try rejectDisabledAccount(user)
            try identity.enforceSCIMActive(user)

            // Sync IdP-managed group memberships and the org role from the
            // token's claims (after the deactivation checks: a denied user
            // must not have authz state written).
            try await identity.syncGroupMemberships(
                user: user,
                provider: provider,
                organizationID: organizationID,
                groupValues: userInfo.groupValues
            )
            try await identity.reconcileOrganizationRole(
                user: user,
                provider: provider,
                organizationID: organizationID,
                groupValues: userInfo.groupValues
            )

            // Authenticate user
            try await req.beginSession(for: user)

            // Retain what RP-initiated logout needs: the provider that issued
            // this session and the raw ID token (sent as id_token_hint so the
            // IdP can end its session without prompting). Distinct keys from
            // the flow-scoped oidc_* values cleared above — these live for
            // the whole login session.
            req.session.data["oidc_login_provider_id"] = providerID.uuidString
            req.session.data["oidc_login_id_token"] = tokenResponse.idToken
            await req.recordAuthEvent(.oidcLogin, user: user, organizationID: organizationID)

            // Redirect to dashboard
            return Response(status: .seeOther, headers: HTTPHeaders([("Location", "/")]))

        } catch {
            req.logger.error("OIDC callback error: \(error)")
            await req.recordAuthEvent(
                .oidcLoginFailed, organizationID: organizationID, metadata: ["error": "\(error)"])

            // Clean up session data on error
            req.session.data["oidc_state"] = nil
            req.session.data["oidc_nonce"] = nil
            req.session.data["oidc_code_verifier"] = nil
            req.session.data["oidc_provider_id"] = nil
            req.session.data["oidc_organization_id"] = nil

            // Redirect to login with error
            return loginRedirect(error: "oidc_failed")
        }
    }

    /// Back to the login page, which explains the error (`LoginForm`).
    private func loginRedirect(error: String) -> Response {
        Response(status: .seeOther, headers: HTTPHeaders([("Location", "/login?error=\(error)")]))
    }

    // MARK: - Helper Methods

    // Provider management goes through the Cedar evaluator like every other
    // org-scoped surface (issue #482 pre-cutover audit: the inline relational
    // reads here were allow decisions invisible to the decision log). Only the
    // error messages remain OIDC-specific. Managing a provider takes
    // `org:manageSignIn`.

    private func verifyOrganizationAccess(req: Request, organizationID: UUID) async throws {
        try await req.authorize(
            "org:read", on: IAMNode(type: .organization, id: organizationID), "Access denied to organization")
    }

    private func verifyOrganizationAdminAccess(req: Request, organizationID: UUID) async throws {
        try await OrganizationAccessService.requireOrganizationAction(
            "org:manageSignIn", organizationID: organizationID, on: req)
    }

    /// A provider that gives the people who sign in a role or a group grants
    /// access, which is `iam:setPolicy`. Every setting of such a provider counts:
    /// pointing it at another identity service decides who gets that access.
    private func requireRoleAdministration(for provider: OIDCProvider, req: Request) async throws {
        guard
            provider.defaultRoleID != nil || !provider.roleMappingsArray.isEmpty
                || !provider.adminClaimValuesArray.isEmpty || !provider.groupMappingsArray.isEmpty
        else { return }
        try await OrganizationAccessService.requireOrganizationAction(
            "iam:setPolicy", organizationID: provider.$organization.id, on: req)
    }

    /// Read paths remain member-accessible and redact admin-only detail when
    /// the authorization decision is false. Evaluator/database failures still
    /// propagate instead of being misreported as a non-admin decision.
    private func isOrganizationAdmin(req: Request, organizationID: UUID) async throws -> Bool {
        try await req.can("org:manageSignIn", on: IAMNode(type: .organization, id: organizationID))
    }

    private func requireUnusedName(_ name: String, organizationID: UUID, on db: any Database) async throws {
        let existingProvider = try await OIDCProvider.query(on: db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$name == name)
            .first()
        guard existingProvider == nil else {
            throw Abort(.badRequest, reason: "A provider with this name already exists in the organization")
        }
    }

    private func validateProviderConfiguration(
        _ request: CreateOIDCProviderRequest, on database: Database, organizationID: UUID
    ) async throws {
        try await requireUnusedName(request.name, organizationID: organizationID, on: database)

        // Validate that either discovery URL or required endpoints are provided
        if let discoveryURL = request.discoveryURL, !discoveryURL.isEmpty {
            // Discovery URL provided, that's sufficient
            return
        }

        // If no discovery URL, check for required individual endpoints. JWKS
        // is mandatory for manual configs: the login callback refuses to
        // validate ID tokens without it, so a provider that passes creation
        // without JWKS would fail every SSO login.
        guard let authEndpoint = request.authorizationEndpoint, !authEndpoint.isEmpty,
            let tokenEndpoint = request.tokenEndpoint, !tokenEndpoint.isEmpty,
            let jwksURI = request.jwksURI, !jwksURI.isEmpty
        else {
            throw Abort(
                .badRequest,
                reason:
                    "Either a discovery URL or all of authorization endpoint, token endpoint, and JWKS URI must be provided"
            )
        }
    }

    /// Copies a validated discovery document onto the provider. The required
    /// metadata fields always overwrite; the OPTIONAL ones (userinfo and
    /// end-session endpoints) follow the rules in the body: preserved across a
    /// same-config refresh, cleared when the provider is repointed at a
    /// different IdP. `discoveryChanged` is the caller's knowledge of whether
    /// the discovery URL itself was newly added or changed.
    func applyDiscoveredConfiguration(
        _ discovery: OIDCDiscoveryDocument, to provider: OIDCProvider, discoveryChanged: Bool,
        explicitUserinfoEndpoint: Bool = false, explicitEndSessionEndpoint: Bool = false
    ) {
        // Optional endpoints the document omits are cleared when the provider
        // is pointing at a (possibly) different IdP — a stale userinfo or
        // logout URL would receive the new IdP's access token or redirect
        // users to the old provider. That's the case when the discovery URL
        // was newly added or changed (covers manual→discovery switches, where
        // no stored issuer exists to compare) or when the discovered issuer
        // differs from the stored one. Exceptions that preserve a value the
        // metadata omits: a same-URL, same-issuer refresh (the edit form
        // resubmitting an unchanged config), and a field the same request
        // explicitly set to a NEW value (`explicit*` — the admin deliberately
        // supplied a fallback for metadata they know is incomplete; a
        // resubmitted unchanged form value does not count as explicit).
        let issuerChanged = provider.issuer != nil && provider.issuer != discovery.issuer
        let clearOmittedOptionals = discoveryChanged || issuerChanged
        provider.issuer = discovery.issuer
        provider.authorizationEndpoint = discovery.authorizationEndpoint
        provider.tokenEndpoint = discovery.tokenEndpoint
        provider.jwksURI = discovery.jwksURI
        provider.tokenEndpointAuthMethodsArray = discovery.tokenEndpointAuthMethodsSupported
        // The allow-listed discovery host vouches for the endpoint hosts it
        // names, so they become fetchable for this provider only (Google serves
        // JWKS from www.googleapis.com, not accounts.google.com). Recorded from
        // the document itself, never from a manually-set endpoint.
        provider.setDiscoveredHosts(from: discovery)
        if discovery.userinfoEndpoint != nil {
            provider.userinfoEndpoint = discovery.userinfoEndpoint
        } else if clearOmittedOptionals && !explicitUserinfoEndpoint {
            provider.userinfoEndpoint = nil
        }
        if discovery.endSessionEndpoint != nil {
            provider.endSessionEndpoint = discovery.endSessionEndpoint
        } else if clearOmittedOptionals && !explicitEndSessionEndpoint {
            provider.endSessionEndpoint = nil
        }
    }

    /// Reads the discovery document of a provider that is about to be saved.
    ///
    /// Without a usable document the provider is saved all the same, with what it had,
    /// and Test can read it later.
    ///
    /// - Parameter refusingMismatch: Whether a document that names another issuer is the
    ///   caller's mistake. It is for a new URL. The form sends an unchanged one along with
    ///   every edit, and whoever wants to switch such a provider off must be able to.
    private func discover(
        url: String, refusingMismatch: Bool, on req: Request
    ) async throws -> OIDCDiscoveryDocument? {
        let discovery: OIDCDiscoveryDocument
        do {
            discovery = try await fetchDiscoveryDocument(url: url, on: req)
            try OIDCValidation.validateDiscoveredEndpoints(discovery)
        } catch {
            req.logger.warning("Failed to fetch OIDC discovery document from discovery URL: \(error)")
            return nil
        }
        do {
            try OIDCValidation.validateIssuer(of: discovery, fetchedFrom: url)
        } catch  where !refusingMismatch {
            req.logger.warning("Ignored an OIDC discovery document: \(error)")
            return nil
        }
        return discovery
    }

    private func fetchDiscoveryDocument(url: String, on req: Request) async throws -> OIDCDiscoveryDocument {
        // Two gates, not either/or. The allow-list is a name-based root of trust
        // the address classifier cannot express (only these IdPs may be talked
        // to at all); the guarded client then classifies the address the name
        // actually resolves to and pins the connection to it, so an allow-listed
        // host that resolves — or rebinds — to an internal address is refused.
        try OIDCValidation.validateAllowedFetchURL(
            url, label: "Discovery URL", configuration: req.controlPlaneConfiguration)

        let response = try await req.guardedHTTPClient.send(
            ClientRequest(method: .GET, url: URI(string: url)))
        return try response.content.decode(OIDCDiscoveryDocument.self)
    }

    // MARK: - OIDC Authentication Helpers

    /// Builds the OIDC callback URI from the deployment's public base URL.
    /// Throws in production when BASE_URL is unset — see
    /// `OIDCValidation.resolveBaseURL`.
    private func oidcRedirectURI(organizationID: UUID, providerID: UUID, on req: Request) throws -> String {
        let baseURL = try OIDCValidation.resolveBaseURL(
            configured: req.controlPlaneConfiguration.string(.baseURL),
            environment: req.application.environment
        )
        return "\(baseURL)/auth/oidc/\(organizationID)/\(providerID)/callback"
    }

    private func exchangeCodeForTokens(
        provider: OIDCProvider,
        code: String,
        codeVerifier: String?,
        organizationID: UUID,
        providerID: UUID,
        on req: Request
    ) async throws -> OIDCTokenResponse {
        guard let tokenEndpoint = provider.tokenEndpoint else {
            throw Abort(.internalServerError, reason: "Token endpoint not configured")
        }

        // Same two gates as the discovery fetch: the stored endpoint may have
        // been set manually or copied from a discovery document. A manually-set
        // host still has to satisfy the global allow-list, and the guarded
        // client below still has to approve the address it resolves to — this
        // request carries the provider's decrypted client secret.
        try OIDCValidation.validateAllowedFetchURL(
            tokenEndpoint,
            label: "Token endpoint",
            perProviderHosts: provider.discoveredHostSet,
            configuration: req.controlPlaneConfiguration)

        let redirectURI = try oidcRedirectURI(
            organizationID: organizationID, providerID: providerID, on: req)

        var form = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
        ]
        if let codeVerifier {
            form["code_verifier"] = codeVerifier
        }
        let secret = try req.secretsEncryption.decrypt(provider.clientSecret)

        for method in OIDCClientAuthentication.toTry(supported: provider.tokenEndpointAuthMethodsArray) {
            var request = ClientRequest(method: .POST, url: URI(string: tokenEndpoint))
            var body = form
            switch method {
            case .post:
                body["client_id"] = provider.clientID
                body["client_secret"] = secret
            case .basic:
                request.headers.replaceOrAdd(
                    name: .authorization,
                    value: OIDCClientAuthentication.basicHeader(clientID: provider.clientID, secret: secret))
            }
            try request.content.encode(body, as: .urlEncodedForm)
            let response = try await req.guardedHTTPClient.send(request)
            if response.status == .ok { return try response.content.decode(OIDCTokenResponse.self) }

            // A refused code is refused for good. Anything else can be about how the
            // client showed its secret, and providers name that in different ways.
            let error = (try? response.content.decode(OIDCTokenError.self, using: JSONDecoder()))?.error
            req.logger.warning(
                "An OIDC provider refused the token request",
                metadata: [
                    "provider_id": .string(providerID.uuidString), "status": .stringConvertible(response.status.code),
                    "method": .string(method.rawValue), "error": .string(String((error ?? "").prefix(64))),
                ])
            guard (400..<500).contains(response.status.code), error != "invalid_grant" else { break }
        }
        throw Abort(.badGateway, reason: "Token exchange failed")
    }

    private func extractUserInfo(
        tokenResponse: OIDCTokenResponse,
        provider: OIDCProvider,
        nonce: String?,
        on req: Request
    ) async throws -> OIDCUserInfo {
        // Validate ID token signature and claims
        let claims = try await validateIDToken(
            idToken: tokenResponse.idToken,
            provider: provider,
            expectedNonce: nonce,
            on: req
        )

        // The groups claim name is configurable per provider, so it is read
        // from the (already verified) token payload rather than decoded into
        // the fixed claims struct.
        var groupValues: [String] = []
        if let groupsClaim = provider.groupsClaim {
            groupValues = try OIDCIdentityService.extractGroupClaimValues(
                idToken: tokenResponse.idToken,
                claim: groupsClaim
            )
        }

        // Some IdPs return `email` in the ID token but only assert
        // `email_verified` in the UserInfo response, and some (e.g. Discord)
        // put only `sub` in the ID token and return every profile claim from
        // UserInfo. Consult the endpoint whenever the ID token leaves a gap so
        // a legitimate first login isn't blocked or created as an anonymous
        // `oidc_<subject>` user. Only its claims for the same subject are
        // trusted (OIDC 5.3.2).
        var userInfo: OIDCUserInfoResponse?
        let userInfoRequiredForVerifiedEmail = claims.email == nil || claims.emailVerified != true
        let shouldFetchUserInfo =
            userInfoRequiredForVerifiedEmail || claims.name == nil || claims.preferredUsername == nil
        if shouldFetchUserInfo, let endpoint = provider.userinfoEndpoint, !endpoint.isEmpty {
            var fetchedInfo: OIDCUserInfoResponse?
            do {
                fetchedInfo = try await fetchUserInfo(
                    endpoint: endpoint, accessToken: tokenResponse.accessToken, provider: provider, on: req)
            } catch {
                req.logger.warning(
                    "oidc_userinfo_fetch_failed",
                    metadata: [
                        "providerId": .string(provider.id?.uuidString ?? "unknown"),
                        "requiredForVerifiedEmail": .stringConvertible(userInfoRequiredForVerifiedEmail),
                        "error": .string(String(reflecting: error)),
                    ])
                if userInfoRequiredForVerifiedEmail {
                    throw error
                }
            }
            if let fetchedInfo {
                guard fetchedInfo.sub == claims.sub else {
                    req.logger.warning(
                        "oidc_userinfo_subject_mismatch",
                        metadata: [
                            "providerId": .string(provider.id?.uuidString ?? "unknown")
                        ])
                    throw Abort(
                        .badGateway,
                        reason: "OIDC UserInfo subject did not match the ID token")
                }
                userInfo = fetchedInfo
            }
        }
        let resolvedEmail = OIDCValidation.resolveEmailVerification(
            idTokenEmail: claims.email,
            idTokenEmailVerified: claims.emailVerified,
            userInfoEmail: userInfo?.email,
            userInfoEmailVerified: userInfo?.emailVerified
        )
        let resolvedProfile = OIDCValidation.resolveProfile(
            idTokenName: claims.name,
            idTokenPreferredUsername: claims.preferredUsername,
            userInfoName: userInfo?.name,
            userInfoNickname: userInfo?.nickname,
            userInfoPreferredUsername: userInfo?.preferredUsername
        )

        return OIDCUserInfo(
            subject: claims.sub,
            email: resolvedEmail.email,
            emailVerified: resolvedEmail.verified,
            name: resolvedProfile.name,
            preferredUsername: resolvedProfile.preferredUsername,
            groupValues: groupValues
        )
    }

    /// Fetches the OIDC UserInfo endpoint with the access token. Used to
    /// recover claims the ID token omits; the caller must confirm the returned `sub`
    /// matches the ID token before trusting the response.
    private func fetchUserInfo(
        endpoint: String,
        accessToken: String,
        provider: OIDCProvider,
        on req: Request
    ) async throws -> OIDCUserInfoResponse {
        // Same two gates as the discovery fetch: HTTPS + host allow-list here,
        // address classification and connection pinning in the guarded client.
        try OIDCValidation.validateAllowedFetchURL(
            endpoint,
            label: "UserInfo endpoint",
            perProviderHosts: provider.discoveredHostSet,
            configuration: req.controlPlaneConfiguration)
        var request = ClientRequest(method: .GET, url: URI(string: endpoint))
        request.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
        let response = try await req.guardedHTTPClient.send(request)
        guard response.status == .ok else {
            throw Abort(.badGateway, reason: "UserInfo request failed")
        }
        return try response.content.decode(OIDCUserInfoResponse.self)
    }

    private func validateIDToken(
        idToken: String,
        provider: OIDCProvider,
        expectedNonce: String?,
        on req: Request
    ) async throws -> OIDCIDTokenClaims {
        // Parse JWT header to get key ID
        let tokenParts = idToken.split(separator: ".")
        guard tokenParts.count == 3 else {
            throw Abort(.badRequest, reason: "Invalid ID token format")
        }

        // Decode the JWT header and pin the algorithm to the asymmetric
        // allow-list before any signature work.
        let headerData = try OIDCValidation.decodeBase64URLSafe(String(tokenParts[0]))
        let header = try JSONDecoder().decode(IDTokenHeader.self, from: headerData)
        try OIDCTokenVerification.requireAllowedAlgorithm(header)

        // Get JWKS from provider
        guard let jwksURI = provider.jwksURI else {
            throw Abort(.internalServerError, reason: "JWKS URI not configured for provider")
        }

        let jwksJSON = try await fetchJWKS(uri: jwksURI, provider: provider, on: req)

        // JWTKit selects the key by the header's `kid` and cross-checks the
        // header `alg` against the key's type (RSA/EC/OKP), so a token can't
        // steer verification onto a mismatched algorithm. Unknown `kid`s are
        // rejected rather than falling back to the first key.
        let verifiers = try await OIDCTokenVerification.makeVerifiers(jwksJSON: jwksJSON, logger: req.logger)
        let claims = try await verifiers.verify(idToken, header: header)

        // Additional claim validation
        try validateIDTokenClaims(claims, provider: provider, expectedNonce: expectedNonce)

        req.logger.info(
            "Successfully validated JWT signature for OIDC token",
            metadata: [
                "provider_id": .string(provider.id?.uuidString ?? "unknown"),
                "subject": .string(claims.sub),
                "issuer": .string(claims.iss),
            ])

        return claims
    }

    /// Fetches the provider's JWKS document as raw JSON; decoding happens
    /// per-key in `OIDCTokenVerification.makeSigners` so one unsupported key
    /// can't invalidate the whole set.
    private func fetchJWKS(uri: String, provider: OIDCProvider, on req: Request) async throws -> Data {
        // Same two gates as the discovery fetch: HTTPS + host allow-list here,
        // address classification and connection pinning in the guarded client.
        try OIDCValidation.validateAllowedFetchURL(
            uri,
            label: "JWKS URI",
            perProviderHosts: provider.discoveredHostSet,
            configuration: req.controlPlaneConfiguration)

        req.logger.debug("Fetching JWKS from URI", metadata: ["uri": .string(uri)])

        let response = try await req.guardedHTTPClient.send(
            ClientRequest(method: .GET, url: URI(string: uri)))
        guard response.status == .ok else {
            throw Abort(.badGateway, reason: "Failed to fetch JWKS from \(uri)")
        }

        guard let body = response.body else {
            throw Abort(.badGateway, reason: "Empty JWKS response from \(uri)")
        }
        return Data(buffer: body)
    }

    private func validateIDTokenClaims(
        _ claims: OIDCIDTokenClaims,
        provider: OIDCProvider,
        expectedNonce: String?
    ) throws {
        // Expiration and issued-at time validation is handled by JWTPayload.verify()

        // Validate issuer (iss). The OIDC spec requires the token's issuer to
        // match the provider's known issuer; skipping it lets a token minted by a
        // different issuer that shares the same JWKS/audience (e.g. another tenant
        // on a multi-tenant IdP) be accepted. Templated multi-tenant issuers (e.g.
        // Entra `common`) are matched by pattern — see `OIDCValidation.issuerMatches`.
        if let expectedIssuer = provider.issuer, !expectedIssuer.isEmpty {
            guard OIDCValidation.issuerMatches(expected: expectedIssuer, actual: claims.iss) else {
                throw Abort(
                    .badRequest,
                    reason: "ID token issuer '\(claims.iss)' does not match expected issuer '\(expectedIssuer)'"
                )
            }
        } else if !(provider.discoveryURL ?? "").isEmpty {
            // Discovery-configured but the issuer was never resolved (a failed
            // discovery fetch at create/update, or an un-derivable backfill). Fail
            // closed rather than accept a token whose issuer we can't verify — the
            // stored endpoints alone would otherwise let a different-issuer token
            // sharing the JWKS/audience through. An admin re-test/refresh populates
            // the issuer. Manual-only providers (no discovery URL) legitimately have
            // no issuer and are not affected by this branch.
            throw Abort(
                .badRequest,
                reason:
                    "OIDC provider issuer is not configured. An administrator must re-test the provider to refresh its discovery metadata before logins can proceed."
            )
        }

        // Validate audience (aud). OIDC Core §3.1.3.7: the token MUST list our
        // client ID as an audience, and MUST be rejected if it carries any
        // audience the client does not trust. `aud` may be a single string or
        // an array (RFC 7519 §4.1.3; Discord uses a single-element array). We
        // keep no allow-list of additional trusted audiences, so our client ID
        // must be the only audience — a multi-audience token is rejected rather
        // than honored on the basis of an untrusted co-audience. (To support
        // multi-audience tokens later, add a trusted-audiences list to the
        // provider and permit those values here.)
        let audiences = claims.aud.values
        guard audiences.contains(provider.clientID) else {
            let list = audiences.joined(separator: ", ")
            throw Abort(
                .badRequest,
                reason: "ID token audience '\(list)' does not include client ID '\(provider.clientID)'"
            )
        }
        let untrusted = audiences.filter { $0 != provider.clientID }
        guard untrusted.isEmpty else {
            throw Abort(
                .badRequest,
                reason: "ID token lists untrusted audiences: \(untrusted.joined(separator: ", "))"
            )
        }

        // OIDC Core §3.1.3.7 step 5: if an azp (authorized party) claim is
        // present, it MUST be our client ID.
        if let azp = claims.azp, azp != provider.clientID {
            throw Abort(
                .badRequest,
                reason: "ID token azp '\(azp)' does not match client ID '\(provider.clientID)'"
            )
        }

        // Validate nonce if provided
        if let expectedNonce = expectedNonce, claims.nonce != expectedNonce {
            throw Abort(.badRequest, reason: "Invalid nonce in ID token")
        }
    }

    // MARK: - Claim Mapping Configuration

    /// Treat an empty groups claim as "not configured".
    private func normalizedGroupsClaim(_ claim: String?) -> String? {
        guard let claim = claim?.trimmingCharacters(in: .whitespacesAndNewlines), !claim.isEmpty else {
            return nil
        }
        return claim
    }

    /// Validate the claim-mapping fields of a create/update request: the
    /// default role and every role mapping must name a role bindable at the
    /// organization, admin claim values must not be blank, and every group
    /// mapping must reference a group in the provider's organization.
    private func validateClaimMappingConfig(
        defaultRoleID: UUID?,
        groupMappings: [OIDCGroupMapping]?,
        adminClaimValues: [String]?,
        roleMappings: [OIDCRoleMapping]?,
        organizationID: UUID,
        on db: Database
    ) async throws {
        if let defaultRoleID {
            do {
                _ = try await MemberRoleResolver.resolve(
                    defaultRoleID,
                    scopeNode: IAMNode(type: .organization, id: organizationID),
                    on: db)
            } catch {
                throw Abort(
                    .badRequest,
                    reason:
                        "Default role '\(defaultRoleID)' is not bindable in this organization: \(abortReason(error))")
            }
        }

        // A blank value would flip role reconciliation into authoritative
        // mode ("adminClaimValues is non-empty") while matching no real
        // token, silently demoting every admin on their next login.
        if let adminClaimValues = adminClaimValues {
            for value in adminClaimValues {
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Abort(.badRequest, reason: "Admin claim values must not be empty")
                }
            }
        }

        // Role mappings: a non-blank claim value bound to a role the org can
        // grant. Same scope check as the member endpoints (issue #608/#611).
        if let roleMappings = roleMappings {
            for mapping in roleMappings {
                guard !mapping.claimValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Abort(.badRequest, reason: "Role mapping claim values must not be empty")
                }
                do {
                    _ = try await MemberRoleResolver.resolve(
                        mapping.roleID,
                        scopeNode: IAMNode(type: .organization, id: organizationID),
                        on: db)
                } catch {
                    throw Abort(
                        .badRequest,
                        reason:
                            "Role mapping for claim value '\(mapping.claimValue)' references a role not bindable in this organization: \(abortReason(error))"
                    )
                }
            }
        }

        guard let groupMappings = groupMappings, !groupMappings.isEmpty else { return }

        for mapping in groupMappings {
            guard !mapping.claimValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Abort(.badRequest, reason: "Group mapping claim values must not be empty")
            }
        }

        let groupIDs = Set(groupMappings.map { $0.groupID })
        let orgGroupCount = try await Group.query(on: db)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$id ~~ Array(groupIDs))
            .count()
        guard orgGroupCount == groupIDs.count else {
            throw Abort(.badRequest, reason: "Group mappings must reference groups in this organization")
        }
    }

    /// Keeps the roles that a request names until they are saved. One that was
    /// removed since it was checked would leave people without access when they
    /// sign in.
    private func keepRoles(_ defaultRoleID: UUID?, _ mappings: [OIDCRoleMapping]?, on db: any Database) async throws {
        let roleIDs = Set((mappings ?? []).map(\.roleID) + [defaultRoleID].compactMap(\.self))
        for id in roleIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await IAMRoleDefinition.keepRow(id, on: db) else {
                throw Abort(.conflict, reason: "A role that this names was just removed. Load the roles again")
            }
        }
    }

    /// The human-readable reason from an error, preferring an `AbortError`'s
    /// own reason so a resolver rejection surfaces its explanation.
    private func abortReason(_ error: any Error) -> String {
        (error as? any AbortError)?.reason ?? String(describing: error)
    }

}
