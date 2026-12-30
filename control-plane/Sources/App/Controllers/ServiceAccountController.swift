import Fluent
import Foundation
import Vapor

/// Service accounts (issue #491): project-scoped machine principals, plus the
/// workload registrations mapping SPIFFE identities to them.
///
/// A service account is a resource in the IAM tree (`serviceaccount:*`
/// actions under its project, including `impersonate`) *and* a principal —
/// its project role is an ordinary `role_bindings` row written through the
/// same ceiling-reported path user and group grants use.
struct ServiceAccountController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let projectScoped = routes.grouped("api", "projects", ":projectID", "service-accounts")
        projectScoped.get(use: list)
        projectScoped.post(use: create)

        let accounts = routes.grouped("api", "service-accounts", ":serviceAccountID")
        accounts.get(use: read)
        accounts.patch(use: update)
        accounts.delete(use: delete)
        let role = accounts.grouped(DeprecatedEndpointMiddleware())
        role.put("project-role", use: setProjectRole)
        role.delete("project-role", use: clearProjectRole)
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
        /// The seeded roles the account holds on its project, from its active
        /// bindings (normally zero or one).
        let projectRoles: [String]
        let labels: [String: String]
        let annotations: [String: String]
        let createdAt: Date?
        let updatedAt: Date?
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

    struct SetProjectRoleRequest: Content {
        /// A seeded role name: viewer, operator, editor, or admin.
        let role: String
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
        let rolesByAccount = try await projectRolesByAccount(
            accountIDs: accounts.compactMap(\.id), projectID: projectID, on: req.db)
        return try accounts.map { account in
            let id = try account.requireID()
            return response(account, id: id, projectID: projectID, projectRoles: rolesByAccount[id] ?? [])
        }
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

        let payload = try response(account, id: account.requireID(), projectID: projectID, projectRoles: [])
        let response = Response(status: .created)
        try response.content.encode(payload)
        return response
    }

    /// GET /api/service-accounts/:serviceAccountID
    func read(req: Request) async throws -> ServiceAccountResponse {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: accountID))
        let roles = try await projectRolesByAccount(
            accountIDs: [accountID], projectID: account.$project.id, on: req.db)
        return response(
            account, id: accountID, projectID: account.$project.id, projectRoles: roles[accountID] ?? [])
    }

    /// PATCH /api/service-accounts/:serviceAccountID
    func update(req: Request) async throws -> ServiceAccountResponse {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:update", on: IAMNode(type: .serviceAccount, id: accountID))

        let body = try req.content.decodeValidated(UpdateServiceAccountRequest.self)
        if let description = body.description {
            account.accountDescription = description
        }
        let labels = try await req.authorizedMetadataChange(
            body.labels, annotations: body.annotations, to: account,
            at: IAMNode(type: .serviceAccount, id: accountID))
        try await account.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)
        let roles = try await projectRolesByAccount(
            accountIDs: [accountID], projectID: account.$project.id, on: req.db)
        return response(
            account, id: accountID, projectID: account.$project.id, projectRoles: roles[accountID] ?? [])
    }

    /// DELETE /api/service-accounts/:serviceAccountID
    func delete(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("serviceaccount:delete", on: IAMNode(type: .serviceAccount, id: accountID))

        try await req.db.transaction { db in
            // A grant to the account at the same time has to end first.
            guard try await ServiceAccount.lockRow(accountID, on: db) else {
                throw Abort(.notFound, reason: "Service account not found")
            }
            // Registrations and OIDC trusts cascade with the row; the bindings need explicit
            // cleanup on both sides — those attached *to* the account (it is
            // a node) and those *held by* it (it is a principal). Leaving the
            // held bindings behind would let a recreated principal id (never,
            // with UUIDs, but the offboarding rule stands) inherit them.
            try await RoleBindingService.revokeAll(nodeType: .serviceAccount, nodeID: accountID, on: db)
            try await RoleBindingService.revokeAll(
                principalType: .serviceAccount, principalID: accountID, on: db)
            try await account.delete(on: db)
        }
        return .noContent
    }

    // MARK: - Project role

    /// PUT /api/service-accounts/:serviceAccountID/project-role — grant the
    /// account a seeded role on its project, replacing any existing one. This
    /// is an IAM policy write on the project, gated and ceiling-reported
    /// exactly like user and group grants.
    func setProjectRole(req: Request) async throws -> Response {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        let projectID = account.$project.id
        try await req.authorize("iam:setPolicy", on: IAMNode(type: .project, id: projectID))

        let body = try req.content.decode(SetProjectRoleRequest.self)
        guard let role = IAMRole(rawValue: body.role) else {
            throw Abort(.badRequest, reason: "Invalid role; must be one of: viewer, operator, editor, admin")
        }

        // A ceiling in force on this project (or above it) may narrow what
        // this grant reaches — reported with the response (#484, STR-110).
        let proposed = ProposedBinding(
            principalType: .serviceAccount,
            principalID: accountID,
            role: role,
            node: IAMNode(type: .project, id: projectID)
        )

        let actorID = req.actingUserID
        try await req.db.transaction { db in
            try await ProjectTransferIAM.lockAuthorizedProject(
                IAMNode(type: .project, id: projectID), cache: req.iamCache, on: db)
            // Two of these at once would leave the account with two roles.
            guard try await ServiceAccount.lockRow(accountID, on: db) else { throw Abort(.notFound) }
            // Replace, not accumulate: one project role per account, the same
            // shape the member endpoints keep for users.
            try await RoleBindingService.revoke(
                principalType: .serviceAccount,
                principalID: accountID,
                nodeType: .project,
                nodeID: projectID,
                on: db
            )
            try await RoleBindingService.grant(
                principalType: .serviceAccount,
                principalID: accountID,
                role: role,
                nodeType: .project,
                nodeID: projectID,
                createdBy: actorID,
                on: db
            )
        }
        return try await GuardrailWriteReport.report(for: proposed, req: req)
            .encodeResponse(status: .ok, for: req)
    }

    /// DELETE /api/service-accounts/:serviceAccountID/project-role
    func clearProjectRole(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        let projectID = account.$project.id
        try await req.authorize("iam:setPolicy", on: IAMNode(type: .project, id: projectID))

        try await RoleBindingService.revoke(
            principalType: .serviceAccount,
            principalID: accountID,
            nodeType: .project,
            nodeID: projectID,
            on: req.db
        )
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

        let body = try req.content.decode(CreateRegistrationRequest.self)
        let spiffeID = try WorkloadRegistry.validateRegistrable(spiffeID: body.spiffeId)

        let registration = WorkloadRegistration(
            spiffeID: spiffeID,
            kind: .serviceAccount,
            serviceAccountID: accountID,
            createdBy: req.actingUserID
        )
        do {
            try await registration.save(on: req.db)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            // One identity, one principal: the registry is a function.
            throw Abort(.conflict, reason: "This SPIFFE ID is already registered")
        }

        let response = Response(status: .created)
        try response.content.encode(try WorkloadRegistrationResponse(registration))
        return response
    }

    /// DELETE /api/service-accounts/:serviceAccountID/registrations/:registrationID
    /// — same grant-shaped gate as attaching one.
    func deleteRegistration(req: Request) async throws -> HTTPStatus {
        let account = try await loadAccount(req)
        let accountID = try account.requireID()
        try await req.authorize("iam:setPolicy", on: IAMNode(type: .project, id: account.$project.id))

        let registrationID = try req.requireUUIDParameter("registrationID", reason: "Invalid registration ID")
        guard
            let registration = try await WorkloadRegistration.query(on: req.db)
                .filter(\.$id == registrationID)
                .filter(\.$serviceAccount.$id == accountID)
                .first()
        else {
            throw Abort(.notFound, reason: "Registration not found")
        }
        try await registration.delete(on: req.db)
        return .noContent
    }

    // MARK: - Helpers

    private func response(
        _ account: ServiceAccount, id: UUID, projectID: UUID, projectRoles: [String]
    ) -> ServiceAccountResponse {
        ServiceAccountResponse(
            id: id,
            name: account.name,
            description: account.accountDescription,
            projectId: projectID,
            projectRoles: projectRoles,
            labels: account.labels,
            annotations: account.annotations,
            createdAt: account.createdAt,
            updatedAt: account.updatedAt
        )
    }

    /// The seeded role names each account holds on the project, from its
    /// active bindings. Custom-role bindings are not representable in this
    /// summary and are omitted; the who-can API reports them.
    private func projectRolesByAccount(
        accountIDs: [UUID], projectID: UUID, on db: any Database
    ) async throws -> [UUID: [String]] {
        guard !accountIDs.isEmpty else { return [:] }
        let bindings = try await RoleBinding.query(on: db)
            .filter(\.$principalType == IAMPrincipalType.serviceAccount.rawValue)
            .filter(\.$principalID ~~ accountIDs)
            .filter(\.$nodeType == IAMNodeType.project.rawValue)
            .filter(\.$nodeID == projectID)
            .active()
            .all()
        var roles: [UUID: [String]] = [:]
        for binding in bindings {
            guard let role = IAMRole(seededID: binding.roleID) else { continue }
            roles[binding.principalID, default: []].append(role.rawValue)
        }
        return roles.mapValues { $0.sorted() }
    }

    func loadAccount(_ req: Request) async throws -> ServiceAccount {
        let accountID = try req.requireUUIDParameter("serviceAccountID", reason: "Invalid service account ID")
        guard let account = try await ServiceAccount.find(accountID, on: req.db) else {
            throw Abort(.notFound, reason: "Service account not found")
        }
        return account
    }
}
