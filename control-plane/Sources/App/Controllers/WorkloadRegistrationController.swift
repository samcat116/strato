import Fluent
import Foundation
import Vapor

/// The workload registry surface (issue #491).
///
/// The registry inventory and direct workload registration are system-admin
/// platform plumbing, like the SPIRE inventory at `/api/workload-identity`:
/// registering an identity creates a *principal*, which is not itself a node
/// in the IAM tree. What it may do is up to the policies that name it.
struct WorkloadRegistrationController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let registrations = routes.grouped("api", "workload-registrations")
        registrations.get(use: list)
        registrations.post(use: create)
        registrations.delete(":registrationID", use: delete)
    }

    // MARK: - DTOs

    struct CreateWorkloadRegistrationRequest: Content, ValidatedRequestBody {
        let spiffeId: String
        /// Administrative scoping for the registered workload. Grants
        /// nothing: machine principals hold access only via bindings.
        let organizationId: UUID
        var displayName: String?

        mutating func validate() throws {
            displayName = try Validate.name(displayName, "displayName")
        }
    }

    // MARK: - Registry (system admin)

    /// GET /api/workload-registrations — the registry: agents, service
    /// accounts, and directly registered workloads (including every VM's
    /// instance identity).
    ///
    /// Paged and filterable, which it was not before STR-55 made it
    /// fleet-sized. Both of this feature's remediation paths — the `409` a
    /// create answers when a constraint could not be satisfied, and the
    /// backfill's stranded-VM warning — send an operator here to look for a
    /// squatted SPIFFE ID, so an unbounded listing of one row per VM would make
    /// the diagnostics unusable exactly when they are needed. `spiffeId` turns
    /// that lookup into an exact match; `kind`, `vmOwned` and `sandboxOwned` narrow the
    /// inventory view.
    func list(req: Request) async throws -> PagedResponse<
        ServiceAccountController.WorkloadRegistrationResponse
    > {
        try await req.requirePlatformAction("platform:readWorkloadIdentities")
        let paging = try ListPaging.decode(from: req)

        var query = WorkloadRegistration.query(on: req.db)
        if let rawKind = req.query[String.self, at: "kind"] {
            guard let kind = WorkloadRegistrationKind(rawValue: rawKind) else {
                throw Abort(
                    .badRequest,
                    reason:
                        "Invalid kind; must be one of: \(WorkloadRegistrationKind.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            query = query.filter(\.$kind == kind)
        }
        // Exact match, not a prefix search: a SPIFFE ID is a lookup key, and
        // the operator diagnosing a squat has the whole URI in hand.
        if let spiffeID = req.query[String.self, at: "spiffeId"] {
            query = query.filter(\.$spiffeID == spiffeID)
        }
        // `boolQuery`, not `query[Bool.self, at:]`: the latter reads a missing
        // key as `false`, which would make an unfiltered listing quietly exclude
        // every VM's identity — the majority of the table.
        if let vmOwned = try req.boolQuery("vmOwned") {
            query = vmOwned ? query.filter(\.$vm.$id != nil) : query.filter(\.$vm.$id == nil)
        }
        if let sandboxOwned = try req.boolQuery("sandboxOwned") {
            query =
                sandboxOwned
                ? query.filter(\.$sandbox.$id != nil) : query.filter(\.$sandbox.$id == nil)
        }

        if let search = req.query[String.self, at: "search"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !search.isEmpty
        {
            // A guest's registration stores no name, so its own is searched.
            query =
                query
                .join(VM.self, on: \WorkloadRegistration.$vm.$id == \VM.$id, method: .left)
                .join(Sandbox.self, on: \WorkloadRegistration.$sandbox.$id == \Sandbox.$id, method: .left)
                .group(.or) { any in
                    for column in ["spiffe_id", "display_name", "agent_name"] {
                        any.filter(
                            .caseInsensitiveContains(
                                schema: WorkloadRegistration.schema, column: column, value: search))
                    }
                    any.filter(.caseInsensitiveContains(schema: VM.schema, column: "name", value: search))
                    any.filter(.caseInsensitiveContains(schema: Sandbox.schema, column: "name", value: search))
                }
        }

        let total = try await query.copy().count()
        guard paging.offset < total else {
            return PagedResponse(items: [], total: total, limit: paging.limit, offset: paging.offset)
        }
        let expected = min(paging.limit, total - paging.offset)
        let rows = try await query.sort(\.$spiffeID)
            .range(paging.offset..<(paging.offset + expected))
            .all()
        let names = try await GuestIdentity.guestNames(for: rows, on: req.db)
        let organizations = try await WorkloadRegistration.currentOrganizationIDs(of: rows, on: req.db)

        return PagedResponse(
            items: try rows.map { row in
                let id = try row.requireID()
                return try ServiceAccountController.WorkloadRegistrationResponse(
                    row, displayName: names[id], organizationID: organizations[id])
            },
            // A short page is the last one: rows were deleted after the count.
            total: rows.count < expected ? paging.offset + rows.count : total,
            limit: paging.limit,
            offset: paging.offset
        )
    }

    /// POST /api/workload-registrations — register a customer workload's
    /// SPIFFE identity as a principal in its own right. The registration row
    /// *is* the principal (`principal_type = workload`, id = row id).
    func create(req: Request) async throws -> Response {
        try await req.requirePlatformAction("platform:manageWorkloadIdentities")
        let body = try req.content.decodeValidated(CreateWorkloadRegistrationRequest.self)

        // Same reserved-namespace rule as the service-account endpoint: even
        // an admin does not hand out platform-owned identities through the registry.
        let spiffeID = try WorkloadRegistry.validateRegistrable(spiffeID: body.spiffeId)
        guard try await Organization.find(body.organizationId, on: req.db) != nil else {
            throw Abort(.notFound, reason: "Organization not found")
        }

        let registration = WorkloadRegistration(
            spiffeID: spiffeID,
            kind: .workload,
            organizationID: body.organizationId,
            displayName: body.displayName,
            createdBy: req.actingUserID
        )
        do {
            try await registration.save(on: req.db)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "This SPIFFE ID is already registered")
        }

        let response = Response(status: .created)
        try response.content.encode(try ServiceAccountController.WorkloadRegistrationResponse(registration))
        return response
    }

    /// DELETE /api/workload-registrations/:registrationID — the admin
    /// revocation lever, for any kind. Deleting a workload-kind row deletes
    /// the principal, so its bindings go with it (the offboarding rule).
    ///
    /// A VM's instance identity (STR-55) is deletable here on purpose, and this
    /// is the only revocation lever there is: refusing VM-owned rows would mean
    /// a compromised instance identity could not be revoked without deleting
    /// the VM, trading a recoverable operational mistake for an unrecoverable
    /// security one. It is a one-way door — identity is granted at VM create
    /// and there is no re-enable — so the removal is logged loudly rather than
    /// silently. Nothing re-creates the row on the next sync: a self-heal would
    /// undo the only revocation lever on a delay nobody can predict.
    func delete(req: Request) async throws -> HTTPStatus {
        try await req.requirePlatformAction("platform:manageWorkloadIdentities")
        let registrationID = try req.requireUUIDParameter("registrationID", reason: "Invalid registration ID")
        guard let registration = try await WorkloadRegistration.find(registrationID, on: req.db) else {
            throw Abort(.notFound, reason: "Registration not found")
        }
        if let vmID = registration.$vm.id {
            req.logger.warning(
                "Revoking a VM's instance identity; it cannot be reissued for this VM",
                metadata: [
                    "strato.vm.id": .string(vmID.uuidString),
                    "spiffe_id": .string(registration.spiffeID),
                ])
        }
        if let sandboxID = registration.$sandbox.id {
            // Same one-way door as a VM's (STR-166): a sandbox's identity is
            // granted only at create, so it cannot be reissued for this sandbox.
            req.logger.warning(
                "Revoking a sandbox's instance identity; it cannot be reissued for this sandbox",
                metadata: [
                    "strato.sandbox.id": .string(sandboxID.uuidString),
                    "spiffe_id": .string(registration.spiffeID),
                ])
        }

        let revoked = try await req.db.transaction { db -> GuestIdentityAudit.Subject? in
            if let owner = registration.$serviceAccount.id {
                guard try await ServiceAccount.lockRow(owner, on: db) else {
                    throw Abort(.notFound, reason: "Service account not found")
                }
            }
            // A policy that names it at the same time has to be saved first.
            guard try await WorkloadRegistration.lockRow(registrationID, on: db) else {
                throw Abort(.notFound, reason: "Registration not found")
            }
            if registration.kind == .workload {
                try await RoleBindingService.revokeAll(
                    principalType: .workload, principalID: registrationID, on: db)
            }
            try await registration.delete(on: db)
            if let owner = registration.$serviceAccount.id {
                try await ServiceBucketRoles.identityChanged(registration.spiffeID, for: owner, on: db)
            }

            // Whether or not it could have certificates: this ends its JWT-SVIDs
            // and its access to the API as well.
            let guest: GuestCertificatePolicy.Guest?
            if let vmID = registration.$vm.id {
                guest = try await VM.find(vmID, on: db).map(GuestCertificatePolicy.Guest.init)
            } else if let sandboxID = registration.$sandbox.id {
                guest = try await Sandbox.find(sandboxID, on: db).map(GuestCertificatePolicy.Guest.init)
            } else {
                guest = nil
            }
            guard let guest else { return nil }
            return try await GuestIdentityAudit.Subject(
                guest, spiffeID: registration.certificateSPIFFEID ?? registration.spiffeID, on: db)
        }
        if let owner = registration.$serviceAccount.id {
            await ServiceBucketRoles.notify(owner, req)
        }
        if let revoked {
            await GuestIdentityAudit.invalidated(revoked, because: .revoked, app: req.application, req: req)
        }
        return .noContent
    }
}
