import Fluent
import Foundation
import StratoShared
import Vapor

extension ServiceAccountController {
    struct CreateOIDCTrustRequest: Content {
        let name: String
        let issuer: String
        let subject: String?
        var audience: String?
        var claims: [String: String]?

        func trust(accountID: UUID, creator: IAMPrincipal, configuration: ControlPlaneConfiguration) throws
            -> ServiceAccountOIDCTrust
        {
            let row = ServiceAccountOIDCTrust()
            row.$serviceAccount.id = accountID
            row.createdBy = creator.subject
            row.name = try Validate.name(name)
            row.issuer = try exact(issuer, "issuer")
            try OIDCValidation.validateAllowedFetchURL(issuer, label: "Issuer", configuration: configuration)
            guard let url = URL(string: issuer, encodingInvalidCharacters: false),
                url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
            else {
                throw Abort(.badRequest, reason: "Issuer must be an HTTPS URL without credentials, query or fragment")
            }
            row.subject = try exact(subject ?? "", "subject")
            row.audience = try exact(
                audience ?? OAuthController.publicOrigin(configuration: configuration), "audience")
            guard row.audience != InstanceBucketAccess.audience else {
                throw Abort(.badRequest, reason: "This audience is reserved for object storage")
            }
            let conditions = claims ?? [:]
            guard conditions.count <= 16 else {
                throw Abort(.badRequest, reason: "Specify at most 16 extra claims")
            }
            for (key, value) in conditions {
                _ = try exact(key, "claim name", max: Validate.nameLength)
                guard !["iss", "aud", "sub", "exp", "nbf", "iat"].contains(key) else {
                    throw Abort(.badRequest, reason: "'\(key)' is checked separately and cannot be an extra claim")
                }
                _ = try exact(value, "claim value")
            }
            row.claims = conditions

            // Only IDs in the repo prefix count. Branch and environment names
            // can themselves contain text that looks like an immutable ID.
            if url.host?.lowercased() == "token.actions.githubusercontent.com" {
                if let id = conditions["repository_id"] {
                    guard id.wholeMatch(of: /[0-9]+/) != nil else {
                        throw Abort(.badRequest, reason: "GitHub repository_id must be numeric")
                    }
                } else if row.subject.prefixMatch(of: /repo:[A-Za-z0-9._-]+@[0-9]+\/[A-Za-z0-9._-]+@[0-9]+(:|$)/) == nil
                {
                    throw Abort(
                        .badRequest,
                        reason:
                            "GitHub subject must include numeric owner and repository IDs (repo:owner@123/repo@456) or require a repository_id claim"
                    )
                }
            }
            return row
        }

        /// Never trim a matching condition into a different identity.
        private func exact(_ value: String, _ field: String, max: Int = Validate.textLength) throws -> String {
            let trimmed = try Validate.name(value, field, max: max)
            guard trimmed == value, value.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw Abort(.badRequest, reason: "'\(field)' contains control characters or surrounding whitespace")
            }
            guard value.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]")) == nil else {
                throw Abort(.badRequest, reason: "'\(field)' must be exact. Wildcards are not allowed")
            }
            return value
        }
    }

    struct OIDCTrustResponse: Content {
        let id: UUID
        let serviceAccountId: UUID
        let name: String
        let issuer: String
        let audience: String
        let subject: String
        let claims: [String: String]
        let createdBy: String
        let createdAt: Date?
        let lastUsedAt: Date?

        init(_ row: ServiceAccountOIDCTrust) throws {
            id = try row.requireID()
            serviceAccountId = row.$serviceAccount.id
            name = row.name
            issuer = row.issuer
            audience = row.audience
            subject = row.subject
            claims = row.claims
            createdBy = row.createdBy
            createdAt = row.createdAt
            lastUsedAt = row.lastUsedAt
        }
    }

    func listOIDCTrusts(req: Request) async throws -> [OIDCTrustResponse] {
        let id = try await loadAccount(req).requireID()
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: id))
        return try await ServiceAccountOIDCTrust.query(on: req.db)
            .filter(\.$serviceAccount.$id == id).sort(\.$name).all().map(OIDCTrustResponse.init)
    }

    func createOIDCTrust(req: Request) async throws -> Response {
        let account = try await loadAccount(req)
        let id = try account.requireID()
        let project = IAMNode(type: .project, id: account.$project.id)
        try await req.authorize("iam:setPolicy", on: project)
        let change = try await req.authorizeChange(ofServiceAccounts: [id])
        let trust = try req.content.decode(CreateOIDCTrustRequest.self).trust(
            accountID: id, creator: req.requireActingPrincipal(), configuration: req.controlPlaneConfiguration)

        do {
            try await req.db.transaction { db in
                try await ProjectTransferIAM.lockAuthorizedProject(project, cache: req.iamCache, on: db)
                // Serialize the count and insert with other edits on this account.
                guard try await ServiceAccount.lockRow(id, on: db) else { throw Abort(.notFound) }
                try await change.confirm(on: db)
                let count = try await ServiceAccountOIDCTrust.query(on: db).filter(\.$serviceAccount.$id == id).count()
                guard count < ServiceAccountOIDCTrust.limit else {
                    throw Abort(
                        .conflict,
                        reason: "A service account can have at most \(ServiceAccountOIDCTrust.limit) OIDC trusts")
                }
                try await trust.create(on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "An OIDC trust with this name already exists on this service account")
        }
        await auditTrust(.oidcTrustCreated, trust, project: project, req: req)
        return try await OIDCTrustResponse(trust).encodeResponse(status: .created, for: req)
    }

    func deleteOIDCTrust(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let id = try account.requireID()
        let project = IAMNode(type: .project, id: account.$project.id)
        try await req.authorize("iam:setPolicy", on: project)
        let change = try await req.authorizeChange(ofServiceAccounts: [id])
        let trustID = try req.requireUUIDParameter("trustID", reason: "Invalid OIDC trust ID")
        let trust = try await req.db.transaction { db in
            try await ProjectTransferIAM.lockAuthorizedProject(project, cache: req.iamCache, on: db)
            guard try await ServiceAccount.lockRow(id, on: db),
                let row = try await ServiceAccountOIDCTrust.query(on: db)
                    .filter(\.$serviceAccount.$id == id).filter(\.$id == trustID).first()
            else { throw Abort(.notFound, reason: "OIDC trust not found") }
            try await change.confirm(on: db)
            try await row.delete(on: db)
            return row
        }
        await auditTrust(.oidcTrustDeleted, trust, project: project, req: req)
        return .noContent
    }

    /// Records the whole condition, because a removed trust leaves nothing else to look at.
    private func auditTrust(_ event: AuditEventType, _ trust: ServiceAccountOIDCTrust, project: IAMNode, req: Request)
        async
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let claims = (try? encoder.encode(trust.claims)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        await req.audit.record(
            AuditRecord(
                eventType: event.rawValue, userID: req.actingUserID, username: req.auditUsername,
                apiKeyID: req.apiKey?.id,
                organizationID: try? await CrossOrgBindingGate.rootOrganizationID(of: project, on: req.db),
                method: req.method.rawValue, path: req.url.path, resourceType: "oidc-trusts",
                resourceID: trust.id?.uuidString, sourceIP: req.auditClientIP,
                metadata: [
                    "projectId": project.id.uuidString, "serviceAccountId": trust.$serviceAccount.id.uuidString,
                    "name": trust.name, "issuer": trust.issuer, "subject": trust.subject, "audience": trust.audience,
                    "claims": claims,
                ].merging(await req.auditActorMetadata()) { $1 }))
    }
}
