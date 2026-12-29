import Fluent
import Vapor

struct SCIMTokenController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        // SCIM token management routes: /organizations/:organizationID/settings/scim-tokens
        let tokens = routes.grouped("organizations", ":organizationID", "settings", "scim-tokens")

        tokens.get(use: listTokens)
        tokens.post(use: createToken)

        tokens.group(":tokenID") { token in
            token.get(use: getToken)
            token.patch(use: updateToken)
            token.delete(use: deleteToken)
        }
    }

    // MARK: - List Tokens

    @Sendable
    func listTokens(req: Request) async throws -> [SCIMTokenResponse] {
        let organizationID = try await authorizedOrganizationID("scim:read", on: req)

        let tokens = try await SCIMToken.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .sort(\.$createdAt, .descending)
            .all()

        return tokens.map { SCIMTokenResponse(from: $0) }
    }

    // MARK: - Create Token

    @Sendable
    func createToken(req: Request) async throws -> CreateSCIMTokenResponse {
        let organizationID = try await authorizedOrganizationID("scim:manage", on: req)
        // A person only: a token is a credential somebody answers for, so an
        // account that made one can't be deleted while it exists.
        let user = try req.requireActingUser("Creating a SCIM token")

        let request = try req.content.decodeValidated(CreateSCIMTokenRequest.self)

        // Generate token
        let fullToken = SCIMToken.generateToken()
        let tokenHash = SCIMToken.hashToken(fullToken)
        let tokenPrefix = SCIMToken.extractPrefix(fullToken)

        // Calculate expiration if specified
        var expiresAt: Date?
        if let days = request.expiresInDays, days > 0 {
            expiresAt = Date().addingTimeInterval(TimeInterval(days) * 24 * 60 * 60)
        }

        guard let userID = user.id else {
            throw Abort(.internalServerError, reason: "User has no ID")
        }

        let scimToken = SCIMToken(
            organizationID: organizationID,
            name: request.name,
            tokenHash: tokenHash,
            tokenPrefix: tokenPrefix,
            isActive: true,
            expiresAt: expiresAt,
            createdByID: userID
        )

        try await scimToken.save(on: req.db)

        return CreateSCIMTokenResponse(scimToken: scimToken, fullToken: fullToken)
    }

    // MARK: - Get Token

    @Sendable
    func getToken(req: Request) async throws -> SCIMTokenResponse {
        let organizationID = try await authorizedOrganizationID("scim:read", on: req)

        guard let tokenIDString = req.parameters.get("tokenID"),
            let tokenID = UUID(uuidString: tokenIDString)
        else {
            throw Abort(.badRequest, reason: "Invalid token ID")
        }

        guard
            let token = try await SCIMToken.query(on: req.db)
                .filter(\.$id == tokenID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "Token not found")
        }

        return SCIMTokenResponse(from: token)
    }

    // MARK: - Update Token

    @Sendable
    func updateToken(req: Request) async throws -> SCIMTokenResponse {
        let organizationID = try await authorizedOrganizationID("scim:manage", on: req)

        guard let tokenIDString = req.parameters.get("tokenID"),
            let tokenID = UUID(uuidString: tokenIDString)
        else {
            throw Abort(.badRequest, reason: "Invalid token ID")
        }

        guard
            let token = try await SCIMToken.query(on: req.db)
                .filter(\.$id == tokenID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "Token not found")
        }

        let request = try req.content.decodeValidated(UpdateSCIMTokenRequest.self)

        if let name = request.name {
            token.name = name
        }

        if let isActive = request.isActive {
            token.isActive = isActive
        }

        try await token.save(on: req.db)

        return SCIMTokenResponse(from: token)
    }

    // MARK: - Delete Token

    @Sendable
    func deleteToken(req: Request) async throws -> HTTPStatus {
        let organizationID = try await authorizedOrganizationID("scim:manage", on: req)

        guard let tokenIDString = req.parameters.get("tokenID"),
            let tokenID = UUID(uuidString: tokenIDString)
        else {
            throw Abort(.badRequest, reason: "Invalid token ID")
        }

        guard
            let token = try await SCIMToken.query(on: req.db)
                .filter(\.$id == tokenID)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "Token not found")
        }

        try await token.delete(on: req.db)

        return .noContent
    }

    // MARK: - Helpers

    private func getOrganizationID(from req: Request) throws -> UUID {
        guard let organizationIDString = req.parameters.get("organizationID"),
            let organizationID = UUID(uuidString: organizationIDString)
        else {
            throw Abort(.badRequest, reason: "Invalid organization ID")
        }
        return organizationID
    }

    /// The path's organization, once the caller may `action` on it. SCIM tokens
    /// decide `scim:read` and `scim:manage` rather than the organization's own
    /// `org:update` (STR-410).
    private func authorizedOrganizationID(_ action: String, on req: Request) async throws -> UUID {
        let organizationID = try getOrganizationID(from: req)
        try await OrganizationAccessService.requireOrganizationAction(
            action, organizationID: organizationID, on: req)
        return organizationID
    }
}
