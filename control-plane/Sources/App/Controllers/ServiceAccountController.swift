import Fluent
import Foundation
import Vapor

/// Service accounts (issue #491): project-scoped machine principals, plus the
/// workload registrations mapping SPIFFE identities to them.
///
/// A service account is a resource in the IAM tree (`serviceaccount:*`
/// actions under its project, including `impersonate`) *and* a principal:
/// a policy names it like a person.
///
/// Every route that changes an account, how it signs in or whether it exists calls
/// `Request.authorizeChange(ofServiceAccounts:)`. The project's admins may do that,
/// unless the account is system admin (#2212).
struct ServiceAccountController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let projectScoped = routes.grouped("api", "projects", ":projectID", "service-accounts")
        projectScoped.get(use: list)
        projectScoped.post(use: create)

        let accounts = routes.grouped("api", "service-accounts", ":serviceAccountID")
        accounts.get(use: read)
        accounts.patch(use: update)
        accounts.delete(use: delete)
        accounts.get("buckets", use: buckets)
        accounts.put("buckets", ":bucketId", use: grantBucket)
        accounts.delete("buckets", ":bucketId", use: revokeBucket)
        accounts.get("registrations", use: listRegistrations)
        accounts.post("registrations", use: createRegistration)
        accounts.delete("registrations", ":registrationID", use: deleteRegistration)
        accounts.get("oidc-trusts", use: listOIDCTrusts)
        accounts.post("oidc-trusts", use: createOIDCTrust)
        accounts.delete("oidc-trusts", ":trustID", use: deleteOIDCTrust)
    }

    // MARK: - DTOs

    struct ServiceAccountResponse: Content {
        let id: UUID
        let name: String
        let description: String
        let projectId: UUID
        let labels: [String: String]
        let annotations: [String: String]
        let createdAt: Date?
        let updatedAt: Date?
        /// Only a system admin may then change or delete it, or how it signs in.
        let isSystemAdmin: Bool

        init(_ account: ServiceAccount, isSystemAdmin: Bool) throws {
            self.isSystemAdmin = isSystemAdmin
            id = try account.requireID()
            name = account.name
            description = account.accountDescription
            projectId = account.$project.id
            labels = account.labels
            annotations = account.annotations
            createdAt = account.createdAt
            updatedAt = account.updatedAt
        }
    }

    struct CreateServiceAccountRequest: Content, ValidatedRequestBody {
        var name: String
        var labels: [String: String]? = nil
        var annotations: [String: String]? = nil
        let description: String?

        mutating func validate() throws {
            try Validate.labels(labels, annotations: annotations)
            name = try Validate.name(name)
            try Validate.text(description)
        }
    }

    struct UpdateServiceAccountRequest: Content, ValidatedRequestBody {
        let description: String?
        var labels: [String: String]? = nil
        var annotations: [String: String]? = nil

        mutating func validate() throws {
            try Validate.labels(labels, annotations: annotations)
            try Validate.text(description)
        }
    }

    struct WorkloadRegistrationResponse: Content {
        let id: UUID
        let spiffeId: String
        let kind: String
        let agentName: String?
        let serviceAccountId: UUID?
        let organizationId: UUID?
        /// For a VM's instance-identity registration (STR-55), the VM it names.
        /// Nil on every agent and service-account row.
        let vmId: UUID?
        /// For a sandbox's instance-identity registration (STR-166), the
        /// sandbox it names. Nil on every other row.
        let sandboxId: UUID?
        let displayName: String?
        let createdAt: Date?

        /// - Parameter displayName: overrides the stored label. VM-owned rows
        ///   and sandbox-owned rows store none and are hydrated from the guest's
        ///   current name, so the
        ///   registry never shows a name a rename has already invalidated.
        /// - Parameter organizationID: overrides the stored organization, which
        ///   is where the row was written and not always where its owner is now.
        init(_ row: WorkloadRegistration, displayName: String? = nil, organizationID: UUID? = nil) throws {
            self.id = try row.requireID()
            self.spiffeId = row.spiffeID
            self.kind = row.kind.rawValue
            self.agentName = row.agentName
            self.serviceAccountId = row.$serviceAccount.id
            self.organizationId = organizationID ?? row.$organization.id
            self.vmId = row.$vm.id
            self.sandboxId = row.$sandbox.id
            self.displayName = displayName ?? row.displayName
            self.createdAt = row.createdAt
        }
    }

    struct CreateRegistrationRequest: Content {
        let spiffeId: String
    }

    // MARK: - CRUD

    /// GET /api/projects/:projectID/service-accounts
    func list(req: Request) async throws -> [ServiceAccountResponse] {
        let project = try await req.requireProject()
        let projectID = try project.requireID()
        try await req.authorize("serviceaccount:list", on: IAMNode(type: .project, id: projectID))

        let accounts = try await ServiceAccount.query(on: req.db)
            .filter(\.$project.$id == projectID)
            .filter(req.metadataFilters())
            .sort(\.$name)
            .all()
        let admins = try await SystemAdmins.among(accounts.compactMap(\.id), .serviceAccount, on: req.db)
        return try accounts.map { try ServiceAccountResponse($0, isSystemAdmin: admins.contains($0.requireID())) }
    }

    /// POST /api/projects/:projectID/service-accounts
    func create(req: Request) async throws -> Response {
        let project = try await req.requireProject()
        let projectID = try project.requireID()
        try await req.authorize("serviceaccount:create", on: IAMNode(type: .project, id: projectID))

        let body = try req.content.decodeValidated(CreateServiceAccountRequest.self)
        let name = body.name

        let existing = try await ServiceAccount.query(on: req.db)
            .filter(\.$project.$id == projectID)
            .filter(\.$name == name)
            .first()
        guard existing == nil else {
            throw Abort(.conflict, reason: "A service account with this name already exists in the project")
        }

        let account = ServiceAccount(name: name, description: body.description ?? "", projectID: projectID)
        let labels = try await req.authorizedInitialLabels(
            body.labels, in: IAMNode(type: .project, id: projectID), creatingWith: "serviceaccount:create")
        account.annotations = body.annotations ?? [:]
        do {
            try await account.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // A concurrent create won the (project, name) uniqueness race
            // after our pre-check; same answer as losing the pre-check.
            throw Abort(.conflict, reason: "A service account with this name already exists in the project")
        }

        let payload = try ServiceAccountResponse(account, isSystemAdmin: false)
        let response = Response(status: .created)
        try response.content.encode(payload)
        return response
    }

    /// GET /api/service-accounts/:serviceAccountID
    func read(req: Request) async throws -> ServiceAccountResponse {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: accountID))
        return try await Self.response(account, on: req.db)
    }

    /// PATCH /api/service-accounts/:serviceAccountID
    func update(req: Request) async throws -> ServiceAccountResponse {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:update", on: IAMNode(type: .serviceAccount, id: accountID))
        let change = try await req.authorizeChange(ofServiceAccounts: [accountID])

        let body = try req.content.decodeValidated(UpdateServiceAccountRequest.self)
        if let description = body.description {
            account.accountDescription = description
        }
        let labels = try await req.authorizedMetadataChange(
            body.labels, annotations: body.annotations, to: account,
            at: IAMNode(type: .serviceAccount, id: accountID))
        let actor = try req.requireMutationActor()
        try await req.db.transaction { db in
            try await change.confirm(on: db)
            try await account.save(labelsBy: actor, authorized: labels, on: db)
        }
        return try await Self.response(account, on: req.db)
    }

    /// DELETE /api/service-accounts/:serviceAccountID
    func delete(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:delete", on: IAMNode(type: .serviceAccount, id: accountID))
        let change = try await req.authorizeChange(ofServiceAccounts: [accountID])

        let agents = try await req.db.transaction { db -> [UUID] in
            // A grant to the account at the same time has to end first.
            guard try await ServiceAccount.lockRow(accountID, on: db) else {
                throw Abort(.notFound, reason: "Service account not found")
            }
            try await change.confirm(on: db)
            // Registrations and OIDC trusts cascade with the row; the bindings need explicit
            // cleanup on both sides — those attached *to* the account (it is
            // a node) and those *held by* it (it is a principal). Leaving the
            // held bindings behind would let a recreated principal id (never,
            // with UUIDs, but the offboarding rule stands) inherit them.
            try await RoleBindingService.revokeAll(nodeType: .serviceAccount, nodeID: accountID, on: db)
            try await RoleBindingService.revokeAll(
                principalType: .serviceAccount, principalID: accountID, on: db)
            let agents = try await ServiceBucketRoles.managers(accountID, on: db)
            try await account.delete(on: db)
            return agents
        }
        for agent in agents { await req.agentService.ringDesiredStateDoorbell(agentId: agent.uuidString) }
        return .noContent
    }

    // MARK: - Workload registrations

    /// GET /api/service-accounts/:serviceAccountID/registrations
    func listRegistrations(req: Request) async throws -> [WorkloadRegistrationResponse] {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: accountID))

        return try await WorkloadRegistration.query(on: req.db)
            .filter(\.$serviceAccount.$id == accountID)
            .sort(\.$spiffeID)
            .all()
            // No label hydration: a service account's registrations never carry
            // a `vm_id`, so there is no VM to read a current name from.
            .map { try WorkloadRegistrationResponse($0) }
    }

    /// POST /api/service-accounts/:serviceAccountID/registrations — register
    /// a SPIFFE identity as authenticating to this account. The identity is a
    /// lookup key only; nothing is ever parsed out of it.
    ///
    /// Gated on `iam:setPolicy` on the project, not `serviceaccount:update`:
    /// attaching an identity is what lets a workload act as the account and
    /// inherit everything it holds — grant-shaped power, so it sits behind
    /// the same admin-level gate as the account's role grants, out of
    /// editor reach.
    func createRegistration(req: Request) async throws -> Response {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("iam:setPolicy", on: IAMNode(type: .project, id: account.$project.id))
        let change = try await req.authorizeChange(ofServiceAccounts: [accountID])

        let body = try req.content.decode(CreateRegistrationRequest.self)
        let spiffeID = try WorkloadRegistry.validateRegistrable(spiffeID: body.spiffeId)

        let registration = WorkloadRegistration(
            spiffeID: spiffeID,
            kind: .serviceAccount,
            serviceAccountID: accountID,
            createdBy: req.actingUserID
        )
        do {
            try await req.db.transaction { db in
                try await change.confirm(on: db)
                try await registration.save(on: db)
                try await ServiceBucketRoles.identityAdded(spiffeID, to: accountID, on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // One identity, one principal: the registry is a function.
            throw Abort(.conflict, reason: "This SPIFFE ID is already registered")
        }

        let response = Response(status: .created)
        await ServiceBucketRoles.notify(accountID, req)
        try response.content.encode(try WorkloadRegistrationResponse(registration))
        return response
    }

    /// DELETE /api/service-accounts/:serviceAccountID/registrations/:registrationID
    /// — same grant-shaped gate as attaching one.
    func deleteRegistration(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("iam:setPolicy", on: IAMNode(type: .project, id: account.$project.id))
        let change = try await req.authorizeChange(ofServiceAccounts: [accountID])

        let registrationID = try req.requireUUIDParameter("registrationID", reason: "Invalid registration ID")
        guard
            let registration = try await WorkloadRegistration.query(on: req.db)
                .filter(\.$id == registrationID)
                .filter(\.$serviceAccount.$id == accountID)
                .first()
        else {
            throw Abort(.notFound, reason: "Registration not found")
        }
        try await req.db.transaction { db in
            try await change.confirm(on: db)
            try await registration.delete(on: db)
            try await ServiceBucketRoles.identityChanged(registration.spiffeID, for: accountID, on: db)
        }
        await ServiceBucketRoles.notify(accountID, req)
        return .noContent
    }

    // MARK: - Helpers

    private static func response(_ account: ServiceAccount, on db: any Database) async throws -> ServiceAccountResponse
    {
        let isAdmin = try await !SystemAdmins.among([account.requireID()], .serviceAccount, on: db).isEmpty
        return try ServiceAccountResponse(account, isSystemAdmin: isAdmin)
    }

    func loadAccount(_ req: Request) async throws -> ServiceAccount {
        let accountID = try req.requireUUIDParameter("serviceAccountID", reason: "Invalid service account ID")
        guard let account = try await ServiceAccount.find(accountID, on: req.db) else {
            throw Abort(.notFound, reason: "Service account not found")
        }
        return account
    }
}
