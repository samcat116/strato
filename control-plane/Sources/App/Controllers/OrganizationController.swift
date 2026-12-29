import Foundation
import Vapor
import Fluent
import SQLKit

struct OrganizationController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let organizations = routes.grouped("api", "organizations")
        organizations.get(use: index)
        organizations.get("all", use: listAll)
        organizations.get("invitations", use: myInvitations)
        organizations.post(use: create)

        organizations.group(":organizationID") { org in
            org.get(use: show)
            org.put(use: update)
            org.delete(use: delete)
            org.post("switch", use: switchToOrganization)
            org.get("members", use: getMembers)
            org.post("members", use: addMember)
            org.get("invitations", use: sentInvitations)
            org.get("invitations", "account", use: invitableAccount)
            org.post("invitations", ":invitationID", "accept", use: acceptInvitation)
            org.delete("invitations", ":invitationID", use: cancelInvitation)
            org.delete("members", ":userID", use: removeMember)
            org.grouped(DeprecatedEndpointMiddleware()).patch("members", ":userID", use: updateMemberRole)
        }
    }

    // MARK: - Organization CRUD

    /// System-admin only: every organization, regardless of membership. Backs
    /// admin flows (e.g. assigning an invited user to any org) where the caller
    /// isn't necessarily a member of the target. `index` stays membership-scoped
    /// for the normal org switcher.
    func listAll(req: Request) async throws -> [OrganizationResponse] {
        try await req.requirePlatformAction("platform:readOrganizations", "System admin access required")

        let organizations = try await Organization.query(on: req.db)
            .filter(req.metadataFilters())
            .sort(\.$name)
            .all()
        return organizations.map { OrganizationResponse(from: $0, userRole: nil) }
    }

    func index(req: Request) async throws -> [OrganizationResponse] {
        let filters = try req.metadataFilters()
        // Membership bounds the list; `org:read` decides each row, exactly as
        // `show` does. Membership grants that action, so a member loses a row
        // only to a guardrail or a restricted credential.
        let readable = try await req.canFilter(
            "org:read", on: try await req.callerOrganizationIDs().map { IAMNode(type: .organization, id: $0) }
        ).map(\.id)
        let organizations =
            readable.isEmpty
            ? []
            : try await Organization.query(on: req.db).filter(\.$id ~~ readable)
                .filter(filters).sort(\.$name).all()
        let roles = try await OrganizationRoles.of(req.actingUserID, in: readable, on: req.db)

        return organizations.map { organization in
            OrganizationResponse(
                from: organization,
                userRole: organization.id.flatMap { roles[$0] }
            )
        }
    }

    func show(req: Request) async throws -> OrganizationResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        guard let organization = try await Organization.find(organizationID, on: req.db) else {
            throw Abort(.notFound)
        }

        // Authorization goes through the Cedar evaluator (via
        // OrganizationAccessService).
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        let roles = try await OrganizationRoles.of(req.actingUserID, in: [organizationID], on: req.db)
        return OrganizationResponse(from: organization, userRole: roles[organizationID])
    }

    func create(req: Request) async throws -> OrganizationResponse {
        // A person only: they become the organization's first member and admin,
        // and membership is a relation between people and organizations.
        let user = try req.requireActingUser("Creating an organization")
        // Open by design: any authenticated user may start an organization
        // (they become its admin below). Declared so the default-deny
        // middleware's handler assertion knows this is deliberate.
        try await req.markRowScopedAuthorization()

        let createRequest = try req.content.decodeValidated(CreateOrganizationRequest.self)

        // Check if organization name already exists
        let existingOrg = try await Organization.query(on: req.db)
            .filter(\.$name == createRequest.name)
            .first()

        if existingOrg != nil {
            throw Abort(.conflict, reason: "Organization name already exists")
        }

        // The whole bootstrap is one transaction (STR-374): an organization
        // row commits only with its creator's membership, the authoritative
        // admin binding, the trust-domain claim when that feature is on, and
        // the default project, security group and site. Saving the
        // organization first and the rest afterwards left an organization
        // nobody administered whenever a later step failed, holding its name
        // against a retry. External provisioning (the SPIRE instance behind a
        // trust domain) stays with its reconciler, which reads the committed
        // claim.
        let userID = try user.requireID()
        let organization = try await req.db.transaction { db -> Organization in
            let organization = Organization(
                name: createRequest.name,
                description: createRequest.description ?? "",
                // Labels need no check of their own: the creator becomes the
                // organization's admin below, and a restricted credential was
                // refused above.
                labels: createRequest.labels ?? [:],
                annotations: createRequest.annotations ?? [:]
            )
            try await organization.save(labelsBy: .user(userID), on: db)
            let organizationID = try organization.requireID()

            // Add creator as admin: the retained membership relation and the
            // authoritative role binding.
            try await UserOrganization(
                userID: userID,
                organizationID: organizationID
            ).save(on: db)
            try await RoleBindingService.grant(
                principalType: .user,
                principalID: userID,
                role: .admin,
                nodeType: .organization,
                nodeID: organizationID,
                createdBy: userID,
                on: db
            )

            // Set as current organization if user doesn't have one. Written
            // as a conditional update rather than through the request's user
            // model, so a rolled-back bootstrap leaves nothing behind in
            // memory either.
            try await User.query(on: db)
                .filter(\.$id == userID)
                .filter(\.$currentOrganizationId == nil)
                .set(\.$currentOrganizationId, to: organizationID)
                .update()

            // A first project, so a new organization can create something
            // without hand-making one. The name is a label and nothing more:
            // no resolution reads it (issue #1059 deleted the query that did),
            // so renaming this project is safe and a create that names no
            // project is refused rather than routed here.
            let defaultProject = Project(
                id: UUID(),
                name: "Default Project",
                description: "Default project for \(organization.name)",
                organizationID: organizationID,
                path: ""
            )
            let projectID = try defaultProject.requireID()
            defaultProject.path = Project.path(
                under: OrganizationalUnit.organizationPath(organizationID), projectID: projectID)
            try await defaultProject.create(on: db)

            // Creator binding on that first project (project creation writes
            // an explicit, revocable binding for its creator).
            try await RoleBindingService.grant(
                principalType: .user,
                principalID: userID,
                role: .admin,
                nodeType: .project,
                nodeID: projectID,
                createdBy: userID,
                on: db
            )

            // The mandatory default security group, like any project creation.
            _ = try await SecurityGroupService.ensureDefaultGroup(projectID: projectID, on: db)

            // Give the org a default site (availability zone) so its first
            // compute agent can be enrolled without the operator hand-creating
            // one first — enrollment requires a site.
            try await Site.createDefault(forOrganization: organizationID, named: organization.name, on: db)

            return organization
        }
        if user.currentOrganizationId == nil {
            user.currentOrganizationId = organization.id
        }

        return OrganizationResponse(from: organization, userRole: IAMRole.admin.seededID)
    }

    func update(req: Request) async throws -> OrganizationResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        guard let organization = try await Organization.find(organizationID, on: req.db) else {
            throw Abort(.notFound)
        }

        // Org-admin check through the Cedar evaluator (`org:update`).
        try await OrganizationAccessService.requireAdmin(organizationID: organizationID, on: req)

        let updateRequest = try req.content.decodeValidated(UpdateOrganizationRequest.self)

        let labels = try await req.authorizedLabelChange(
            updateRequest.labels, of: organization, at: IAMNode(type: .organization, id: organizationID))

        if let name = updateRequest.name {
            // Check if new name conflicts with existing organization
            let existingOrg = try await Organization.query(on: req.db)
                .filter(\.$name == name)
                .filter(\.$id != organizationID)
                .first()

            if existingOrg != nil {
                throw Abort(.conflict, reason: "Organization name already exists")
            }

            organization.name = name
        }

        if let description = updateRequest.description {
            organization.description = description
        }
        if let annotations = updateRequest.annotations { organization.annotations = annotations }

        try await organization.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)

        return OrganizationResponse(from: organization, userRole: IAMRole.admin.seededID)
    }

    /// Refuse a delete that would cascade over live workloads, naming the
    /// projects holding them so the operator knows where to look.
    private static func requireNoWorkloads(
        inProjects projectIDs: [UUID], on db: Database
    ) async throws {
        guard !projectIDs.isEmpty else { return }
        let vmProjects = try await VM.query(on: db)
            .filter(\.$project.$id ~~ projectIDs)
            .all()
            .map { $0.$project.id }
        let sandboxProjects = try await Sandbox.query(on: db)
            .filter(\.$project.$id ~~ projectIDs)
            .all()
            .map { $0.$project.id }
        let blocking = Set(vmProjects + sandboxProjects)
        guard !blocking.isEmpty else { return }

        let names = try await Project.query(on: db)
            .filter(\.$id ~~ Array(blocking))
            .all()
            .map(\.name)
            .sorted()
        throw Abort(
            .conflict,
            reason: "Cannot delete organization: \(names.joined(separator: ", ")) "
                + "still contain VMs or sandboxes. Delete or move those workloads first.")
    }

    /// External-Ceph access is intentionally RESTRICT rather than cascading:
    /// deleting it is a credential-revocation workflow, not ordinary project
    /// cleanup. Name the projects before the FK does so an organization delete
    /// never misreports this as a VM or sandbox conflict.
    private static func requireNoCephStorageAccess(
        inProjects projectIDs: [UUID], on db: Database
    ) async throws {
        guard !projectIDs.isEmpty else { return }
        let blocking = Set(
            try await CephProjectAccess.query(on: db)
                .filter(\.$project.$id ~~ projectIDs)
                .all()
                .map { $0.$project.id })
        guard !blocking.isEmpty else { return }
        let names = try await Project.query(on: db)
            .filter(\.$id ~~ Array(blocking))
            .all()
            .map(\.name)
            .sorted()
        throw Abort(
            .conflict,
            reason: "Cannot delete organization: \(names.joined(separator: ", ")) "
                + "still have external Ceph storage access. Delete their Ceph volumes and "
                + "project access first.")
    }

    /// Deleting it means deleting an account on a gateway, which takes an agent.
    private static func requireNoObjectStorage(
        inProjects projectIDs: [UUID], on db: Database
    ) async throws {
        guard !projectIDs.isEmpty else { return }
        let names = Set(
            try await ObjectStorageAccount.query(on: db).filter(\.$project.$id ~~ projectIDs).with(\.$project).all()
                .map(\.project.name))
        guard !names.isEmpty else { return }
        throw Abort(
            .conflict,
            reason: "Cannot delete organization: \(names.sorted().joined(separator: ", ")) still have object storage. "
                + "Give up their space first.")
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        guard let organization = try await Organization.find(organizationID, on: req.db) else {
            throw Abort(.notFound)
        }

        // Ask the evaluator about the delete itself, not `org:update`: a
        // credential or guardrail that withholds `org:delete` alone has to be
        // consulted before any side effect below (STR-370).
        try await OrganizationAccessService.requireOrganizationAction(
            "org:delete", organizationID: organizationID, on: req)

        // Check if this is the default organization
        if organizationID == req.registrationPolicy.defaultOrganizationID {
            throw Abort(.badRequest, reason: "Cannot delete the default organization")
        }

        // The projects that would cascade away with the organization, for the
        // checks below, which name them. The delete itself reads them again
        // under a lock, because one can move to another organization until then.
        let orgProjectIDs = try await Project.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .all(\.$id)
        let ouIDs = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .all(\.$id)
        var ouProjectIDs: [UUID] = []
        if !ouIDs.isEmpty {
            ouProjectIDs = try await Project.query(on: req.db)
                .filter(\.$organizationalUnit.$id ~~ ouIDs)
                .all(\.$id)
        }
        let cascadedProjectIDs = orgProjectIDs + ouProjectIDs

        // Refuse an org whose projects still hold workloads, before touching
        // anything. The FK below is what makes this *correct* under a race;
        // this is what makes it legible — it names the projects instead of
        // surfacing a constraint violation — and it runs ahead of the user
        // updates because those are not inside the transaction and would
        // otherwise persist through a failed delete.
        try await Self.requireNoWorkloads(inProjects: cascadedProjectIDs, on: req.db)
        try await Self.requireNoCephStorageAccess(inProjects: cascadedProjectIDs, on: req.db)
        try await Self.requireNoObjectStorage(inProjects: cascadedProjectIDs, on: req.db)

        // Update users who have this as current organization
        let usersWithCurrentOrg = try await User.query(on: req.db)
            .filter(\.$currentOrganizationId == organizationID)
            .all()

        for user in usersWithCurrentOrg {
            user.currentOrganizationId = nil
            try await user.save(on: req.db)
        }
        // Roles owned by the org (or by a project cascading away with it) go
        // too — a role outliving its owner is bindable nowhere and listed
        // nowhere, while still contributing a grants-field pair to the Cedar
        // schema. That makes this a policy-set change, so it runs inside
        // `withPolicySetChange` and bumps the version when roles actually went.
        let (removed, retiredSigner) = try await PolicySetVersionService.withPolicySetChange(on: req.db) {
            db -> (Int, GuestSigner?) in
            let retiredSigner: GuestSigner?
            let projectIDs = try await Self.lockProjects(ofOrganization: organizationID, on: db)
            // Bindings first: the sweep reads the rows the delete cascades
            // away — the org node, its folders, its projects, and everything
            // each project carries (STR-137) — so it cannot run after them.
            try await ResourceBindingCleanup.revokeBindings(forDeletedOrganization: organizationID, on: db)
            // A rule may name a security group as its remote, the way every
            // project's default group names itself, and that reference refuses
            // the cascade.
            let securityGroupIDs = try await SecurityGroup.query(on: db)
                .filter(\.$project.$id ~~ projectIDs).all(\.$id)
            try await SecurityGroupRule.query(on: db)
                .filter(\.$securityGroup.$id ~~ securityGroupIDs).delete()
            // Projects cascade away with the organization, and VM rows used to
            // cascade away with them — hard-deleted by the database, with no
            // `.absent`, no operation, and no audit, leaving running guests
            // their agents could only learn about as an absence. `project_id`
            // is RESTRICT now (STR-98), so the database refuses instead;
            // translate that into an answer a caller can act on.
            do {
                try await organization.delete(on: db)
                retiredSigner = try await OrgTrustDomain.retire(organizationID: organizationID, on: db)
            } catch let error as any DatabaseError where error.isConstraintFailure {
                throw Abort(
                    .conflict,
                    reason: "Cannot delete organization: it still has sites, or its projects still contain "
                        + "VMs, sandboxes, or external Ceph storage access. Delete the sites, delete or move "
                        + "the workloads and revoke Ceph project access first.")
            }
            var removedRoles = try await RoleStore.deleteOwned(
                by: .organization, ownerID: organizationID, on: db)
            var removedPolicies = try await PolicyStore.deleteOwned(
                by: .organization, ownerID: organizationID, on: db)
            for projectID in projectIDs {
                removedRoles += try await RoleStore.deleteOwned(by: .project, ownerID: projectID, on: db)
                removedPolicies += try await PolicyStore.deleteOwned(by: .project, ownerID: projectID, on: db)
            }
            let removed = removedRoles + removedPolicies
            if removed > 0 {
                try await PolicySetVersionService.bump(
                    reason:
                        "organization deleted: \(removedRoles) owned role(s), \(removedPolicies) owned policy(ies) removed",
                    on: db)
            }
            return (removed, retiredSigner)
        }
        if let retiredSigner {
            await GuestIdentityAudit.signerChanged(
                .retired, organizationID: organizationID, trustDomain: retiredSigner.trustDomain,
                bundleSequence: retiredSigner.bundleSequence, req: req)
        }
        if removed > 0 {
            await req.application.announcePolicySetChange()
        }

        return .noContent
    }

    /// The projects in an organization and its folders, locked so that none can
    /// move away before the transaction ends. One that was moving is left out.
    private static func lockProjects(ofOrganization id: UUID, on db: any Database) async throws -> [UUID] {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw(
            """
            SELECT id FROM projects
            WHERE organization_id = \(bind: id) OR organizational_unit_id IN (
                SELECT id FROM organizational_units WHERE organization_id = \(bind: id))
            ORDER BY id FOR UPDATE
            """
        ).all().map { try $0.decode(column: "id", as: UUID.self) }
    }

    // MARK: - Organization Switching

    func switchToOrganization(req: Request) async throws -> HTTPStatus {
        // A person only: this is the organization their browser opens next.
        let user = try req.requireActingUser("Switching organization")

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Membership check through the Cedar evaluator. System admins may
        // switch to any organization — the same bypass the rest of the API
        // applies.
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        user.currentOrganizationId = organizationID
        try await user.save(on: req.db)

        return .ok
    }

    // MARK: - Member Management

    func getMembers(req: Request) async throws -> [OrganizationMemberResponse] {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Membership check through the Cedar evaluator; the member list stays
        // member-visible (`org:read`).
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        let members = try await UserOrganization.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .with(\.$user)
            .all()

        let roles = try await OrganizationRoles.ofMembers(of: organizationID, on: req.db)
        let displayNames = try await RoleDisplayNames.forRoleIDs(Array(roles.values), on: req.db)
        let readsGroups = try await PolicyUsage.asking {
            try await req.can("group:read", on: IAMNode(type: .organization, id: organizationID))
        }
        let labels =
            readsGroups
            ? try await GroupMembers.labels(
                of: members.map { IAMPrincipal.user($0.$user.id) }, inOrganization: organizationID, on: req.db)
            : nil

        return members.map { userOrg in
            let role = roles[userOrg.$user.id]
            return OrganizationMemberResponse(
                id: userOrg.user.id,
                username: userOrg.user.username,
                displayName: userOrg.user.displayName,
                email: userOrg.user.email,
                role: role,
                roleDisplayName: role.map(displayNames.displayName(forRoleID:)),
                joinedAt: userOrg.createdAt,
                labels: labels.map { $0[.user(userOrg.$user.id)] ?? [] }
            )
        }
    }

    func addMember(req: Request) async throws -> Response {
        // A person only: the invitation says who sent it.
        let currentUser = try req.requireActingUser("Inviting a member")

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        try await OrganizationAccessService.requireOrganizationAction(
            "org:manageMembers", organizationID: organizationID, on: req)

        struct AddMemberRequest: Content {
            let userEmail: String
            /// The account the inviter means. The address alone may lead to
            /// someone else's, because nobody checks who owns it.
            let username: String?
            /// Immutable identity returned by the account lookup.
            let accountID: UUID?
            /// What the invitee may do in the organization from the start. A
            /// policy gives it to them when they accept.
            let access: IAMRole?
            /// The older way to say it, by the ID of a role.
            let role: UUID?
        }

        let addRequest = try req.content.decode(AddMemberRequest.self)
        guard addRequest.access == nil || addRequest.role == nil else {
            throw Abort(.badRequest, reason: "Send either 'access' or 'role', not both")
        }
        let wanted = addRequest.access?.seededID ?? addRequest.role
        if wanted != nil {
            try await Self.requireRoleAdministration(organizationID: organizationID, on: req)
        }

        let targetUser = try await Self.account(withEmail: addRequest.userEmail, on: req.db)
        let targetID = try targetUser.requireID()
        guard addRequest.username == nil || addRequest.username == targetUser.username,
            addRequest.accountID == nil || addRequest.accountID == targetID
        else {
            throw Abort(.conflict, reason: "This email address belongs to a different account")
        }

        let actorID = try currentUser.requireID()
        let node = IAMNode(type: .organization, id: organizationID)
        let resolved: MemberRoleResolver.Resolved?
        if let roleID = wanted {
            resolved = try await MemberRoleResolver.resolve(roleID, scopeNode: node, on: req.db)
        } else {
            resolved = nil
        }

        try await RoleBindingService.withMembershipNodeLocked(
            node, granting: resolved?.id, to: (.user, targetID), on: req.db
        ) { db in
            try await Self.requireNonMember(targetID, organizationID: organizationID, on: db)
            if let pending = try await OrganizationInvitation.query(on: db)
                .filter(\.$user.$id == targetID)
                .filter(\.$organization.$id == organizationID)
                .first()
            {
                guard pending.expiresAt <= Date() else {
                    throw Abort(.conflict, reason: "This user already has a pending invitation")
                }
                try await pending.delete(on: db)
            }
            try await OrganizationInvitation(
                userID: targetID, organizationID: organizationID, invitedBy: actorID, roleID: resolved?.id
            ).save(on: db)
        }

        // Show the inviter the current ceiling analysis for the proposed grant.
        let proposed = resolved.map { resolved in
            ProposedBinding(
                principalType: .user,
                principalID: targetID,
                roleActions: resolved.actions,
                roleLabel: resolved.displayName,
                node: node
            )
        }

        let response = try await report(for: proposed, req: req).encodeResponse(status: .created, for: req)
        if addRequest.role != nil { DeprecatedEndpointMiddleware.mark(response) }
        return response
    }

    /// The ceiling report for a binding this write created, or the empty one
    /// when it created no binding (bare membership).
    private func report(for proposed: ProposedBinding?, req: Request) async -> GrantWriteResponse {
        guard let proposed else { return .noBinding }
        return await GuardrailWriteReport.report(for: proposed, req: req)
    }

    func removeMember(req: Request) async throws -> HTTPStatus {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let userID = try req.requireUUIDParameter("userID", reason: "Invalid user ID")

        // The member also loses every role they hold anywhere in the organization.
        try await OrganizationAccessService.requireOrganizationAction(
            "org:manageMembers", organizationID: organizationID, on: req)
        try await Self.requireRoleAdministration(organizationID: organizationID, on: req)

        guard
            try await UserOrganization.query(on: req.db)
                .filter(\.$user.$id == userID)
                .filter(\.$organization.$id == organizationID)
                .first() != nil
        else {
            throw Abort(.notFound, reason: "User is not a member of this organization")
        }

        let node = IAMNode(type: .organization, id: organizationID)
        try await RoleBindingService.withMembershipNodeLocked(node, to: (.user, userID), on: req.db) { db in
            guard
                let membership = try await UserOrganization.query(on: db)
                    .filter(\.$user.$id == userID)
                    .filter(\.$organization.$id == organizationID)
                    .first()
            else {
                throw Abort(.notFound, reason: "User is not a member of this organization")
            }
            if try await OrganizationAdmins.isLast(userID, of: organizationID, on: db) {
                throw Abort(.badRequest, reason: "Cannot remove the last admin from organization")
            }
            try await membership.delete(on: db)
            // Everything held inside the org goes with the membership — group
            // memberships and bindings across the whole
            // subtree, not just the org node (issue #485). Grants in other
            // orgs stay: those are the other orgs' to revoke.
            try await OffboardingSweep.userLeftOrganization(
                userID: userID, organizationID: organizationID, on: db)
        }

        return .noContent
    }

    func updateMemberRole(req: Request) async throws -> Response {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let userID = try req.requireUUIDParameter("userID", reason: "Invalid user ID")

        try await OrganizationAccessService.requireOrganizationAction(
            "org:manageMembers", organizationID: organizationID, on: req)
        try await Self.requireRoleAdministration(organizationID: organizationID, on: req)

        struct UpdateRoleRequest: Content {
            let role: UUID?
        }

        let updateRequest = try req.content.decode(UpdateRoleRequest.self)

        guard
            try await UserOrganization.query(on: req.db)
                .filter(\.$user.$id == userID)
                .filter(\.$organization.$id == organizationID)
                .first() != nil
        else {
            throw Abort(.notFound, reason: "User is not a member of this organization")
        }

        let node = IAMNode(type: .organization, id: organizationID)
        let resolved: MemberRoleResolver.Resolved?
        if let roleID = updateRequest.role {
            resolved = try await MemberRoleResolver.resolve(roleID, scopeNode: node, on: req.db)
        } else {
            resolved = nil
        }

        // Only the direction that *adds* a binding has anything to report;
        // dropping to bare membership takes access away, which no ceiling
        // bears on.
        let proposed = resolved.map { resolved in
            ProposedBinding(
                principalType: .user,
                principalID: userID,
                roleActions: resolved.actions,
                roleLabel: resolved.displayName,
                node: node
            )
        }

        let actorID = req.actingUserID
        try await RoleBindingService.withMembershipNodeLocked(node, to: (.user, userID), on: req.db) { db in
            guard
                try await UserOrganization.query(on: db)
                    .filter(\.$user.$id == userID)
                    .filter(\.$organization.$id == organizationID)
                    .first() != nil
            else {
                throw Abort(.notFound, reason: "User is not a member of this organization")
            }
            // Prevent changing role if this would remove the last admin. The
            // organization-row lock makes the count and write one invariant
            // across concurrent demotions and removals.
            if resolved?.id != IAMRole.admin.seededID,
                try await OrganizationAdmins.isLast(userID, of: organizationID, on: db)
            {
                throw Abort(.badRequest, reason: "Cannot change role of the last admin")
            }
            try await RoleBindingService.setExclusiveGrant(
                principalType: .user, principalID: userID, roleID: resolved?.id,
                node: node, createdBy: actorID, on: db)
        }

        return try await report(for: proposed, req: req).encodeResponse(status: .ok, for: req)
    }

    /// Granting, changing and removing a role is `iam:setPolicy`, as on every
    /// other route that writes role bindings. `org:update` alone would let its
    /// holder make themselves an admin (#1948).
    private static func requireRoleAdministration(organizationID: UUID, on req: Request) async throws {
        try await OrganizationAccessService.requireOrganizationAction(
            "iam:setPolicy", organizationID: organizationID, on: req)
    }
}
