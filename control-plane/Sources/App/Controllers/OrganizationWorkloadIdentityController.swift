import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// The machines that can act in one organization, and what each may do: its
/// service accounts, VMs, sandboxes, and the workloads registered from outside.
///
/// Read-only. Roles, SPIFFE IDs and certificates are changed where they always
/// were, under their own permissions. The list says who has access, so reading it
/// takes `iam:readPolicy` on the organization, like reading its policies does. On
/// top of that, a VM, sandbox or service account is listed only for callers who
/// can read that one. A directly registered workload is no node of the resource
/// tree, so nothing can grant or refuse reading it alone: the organization's
/// policy readers see the ones registered for that organization.
struct OrganizationWorkloadIdentityController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let identities = routes.grouped("api", "organizations", ":organizationID", "workload-identities")
        identities.get(use: list)
        identities.get("issuer", use: issuer)
        routes.grouped("api", "workload-identity").get("hosts", use: hosts)
    }

    // MARK: - DTOs

    enum IdentityKind: String, Codable, Sendable {
        case serviceAccount = "service_account"
        case vm
        case sandbox
        /// Registered directly, for something that runs outside Strato.
        case workload
    }

    /// What an identity is good for, most far-reaching first, which is also the
    /// order of the list.
    enum IdentityGroup: Int, Codable, Sendable, CaseIterable {
        case access
        case certificate
        /// A service account or outside workload without a role. Someone made it
        /// on purpose, unlike the identity that every VM and sandbox gets.
        case unused
        case idle

        private var name: String {
            switch self {
            case .access: "access"
            case .certificate: "certificate"
            case .unused: "unused"
            case .idle: "idle"
            }
        }

        init(from decoder: any Decoder) throws {
            let name = try decoder.singleValueContainer().decode(String.self)
            guard let group = Self.allCases.first(where: { $0.name == name }) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "Unknown group \(name)"))
            }
            self = group
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(name)
        }
    }

    struct IdentityRole: Content, Equatable {
        let nodeType: IAMNodeType
        /// Nil, like the name, for something whose access the caller can't read,
        /// such as anything outside this organization.
        let nodeId: UUID?
        let nodeName: String?
        let roleId: UUID
        let roleName: String
    }

    /// An authored policy that names the identity as who it permits something.
    struct IdentityPolicy: Content, Equatable {
        /// Nil, like the name, for a policy that the caller can't read, such as
        /// one of another organization.
        let id: UUID?
        let name: String?
    }

    struct IdentitySPIFFEID: Content, Equatable {
        let registrationId: UUID
        let spiffeId: String
    }

    struct Identity: Content {
        /// The principal that role bindings name: the service account, or the
        /// registration of anything else.
        let id: UUID
        let kind: IdentityKind
        let group: IdentityGroup
        let name: String
        let description: String?
        /// The VM or sandbox.
        let resourceId: UUID?
        let status: String?
        let projectId: UUID?
        let projectName: String?
        let hostId: UUID?
        let hostName: String?
        let roles: [IdentityRole]
        /// What it may do without a role.
        let policies: [IdentityPolicy]
        /// The names it signs in to Strato with. Only a service account can have
        /// several, or none.
        let spiffeIds: [IdentitySPIFFEID]
        /// The name in its certificates. Nil while they are turned off.
        let certificateSpiffeId: String?
        /// Its project has moved to another organization since certificates were
        /// turned on, and it gets none until someone turns them on again.
        let certificateNameOutdated: Bool
        let guestIdentityEnabled: Bool?
        let guestIdentityObservation: GuestIdentityObservation?
        let createdAt: Date?
    }

    struct IdentityCounts: Content, Equatable {
        var access = 0
        var certificate = 0
        var unused = 0
        var idle = 0
    }

    struct IdentityListResponse: Content {
        let items: [Identity]
        let total: Int
        let limit: Int
        let offset: Int
        /// How many identities match the filters, idle ones included even where
        /// `items` leaves them out.
        let counts: IdentityCounts
        /// Names of the policies here that permit something without naming who, so
        /// that any of the identities may have more access than its roles say.
        /// Only those the caller can read. Another organization's are left out:
        /// that it lets everyone in is its own business.
        let openPolicies: [String]
    }

    struct IssuerResponse: Content {
        /// Whether this installation has the key service that signs certificates.
        let available: Bool
        /// Nil until certificates are turned on for the organization's first guest.
        let trustDomain: String?
        /// The root that the certificates chain to. Public by nature.
        let bundlePem: String?
        /// VMs and sandboxes with certificates turned on, as far as the caller can
        /// read them.
        let guests: Int
    }

    struct HostResponse: Content {
        let id: UUID
        let name: String
        let status: AgentStatus
        /// VMs and sandboxes placed here that have an identity.
        let guests: Int
        /// Those with certificates turned on.
        let certificates: Int
        /// What the host said about them last. Nil while it has nothing to say.
        let health: GuestCertificateHealth?
    }

    // MARK: - Identities

    /// GET /api/organizations/:organizationID/workload-identities
    func list(req: Request) async throws -> IdentityListResponse {
        let organizationID = try await authorizedOrganizationID(req)
        let paging = try ListPaging.decode(from: req)
        let kind = try req.query[String.self, at: "kind"].map { raw in
            guard let kind = IdentityKind(rawValue: raw) else {
                throw Abort(
                    .badRequest, reason: "Invalid kind; must be one of: service_account, vm, sandbox, workload")
            }
            return kind
        }
        func uuidQuery(_ name: String) throws -> UUID? {
            try req.query[String.self, at: name].map { raw in
                guard let id = UUID(uuidString: raw) else { throw Abort(.badRequest, reason: "Invalid \(name)") }
                return id
            }
        }
        let projectFilter = try uuidQuery("projectId")
        let idFilter = try uuidQuery("id")
        // Whoever asks for one identity by its id wants it whatever it is.
        let includeIdle = try req.boolQuery("includeIdle") ?? (idFilter != nil)
        let search = req.query[String.self, at: "search"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        let nodes = try await OrganizationNodes(organizationID: organizationID, on: req.db)
        var candidates = try await candidates(kind: kind, nodes: nodes, on: req)
        if let idFilter { candidates = candidates.filter { $0.id == idFilter } }
        if let search, !search.isEmpty { candidates = candidates.filter { $0.matches(search) } }

        let bindings = try await bindings(of: candidates, on: req.db)
        // What is granted on a node takes `iam:readPolicy` there to read. The
        // organization's reaches everything in it, unless a guardrail stops it.
        let readable = try await req.canFilter("iam:readPolicy", on: Array(nodes.names.keys))
        let policies = try await PermitPolicies(readable: readable, on: req.db)
        if let projectFilter {
            let isReadable = readable.contains(IAMNode(type: .project, id: projectFilter))
            // Those that live in the project, and those that can act on it.
            candidates = candidates.filter { candidate in
                candidate.projectID == projectFilter
                    || isReadable
                        && bindings[candidate.id, default: []].contains {
                            $0.nodeType == IAMNodeType.project.rawValue && $0.nodeID == projectFilter
                        }
            }
        }

        var counts = IdentityCounts()
        var ranked: [(group: IdentityGroup, key: String, candidate: Candidate)] = []
        for candidate in candidates {
            let group = candidate.group(
                hasAccess: bindings[candidate.id] != nil || policies.byPrincipal[candidate.id] != nil)
            switch group {
            case .access: counts.access += 1
            case .certificate: counts.certificate += 1
            case .unused: counts.unused += 1
            case .idle: counts.idle += 1
            }
            if group != .idle || includeIdle { ranked.append((group, candidate.name.lowercased(), candidate)) }
        }
        ranked.sort {
            ($0.group.rawValue, $0.key, $0.candidate.id.uuidString)
                < ($1.group.rawValue, $1.key, $1.candidate.id.uuidString)
        }

        let page = paging.slice(ranked)
        let roleNames = try await RoleDisplayNames.forRoleIDs(
            page.flatMap { bindings[$0.candidate.id, default: []].map(\.roleID) }, on: req.db)
        let hostNames = try await readableHostNames(page.compactMap(\.candidate.hostID), on: req)
        let trustDomain = try await OrgTrustDomain.query(on: req.db)
            .filter(\.$organizationID == organizationID).filter(\.$phase == .active).first()?.trustDomain

        let items = page.map { group, _, candidate in
            Identity(
                id: candidate.id, kind: candidate.kind, group: group, name: candidate.name,
                description: candidate.description, resourceId: candidate.resourceID, status: candidate.status,
                projectId: candidate.projectID,
                projectName: candidate.projectID.flatMap { nodes.names[IAMNode(type: .project, id: $0)] },
                hostId: candidate.hostID, hostName: candidate.hostID.flatMap { hostNames[$0] },
                roles: bindings[candidate.id, default: []]
                    .compactMap { binding in
                        guard let type = IAMNodeType(rawValue: binding.nodeType) else { return nil }
                        let node = IAMNode(type: type, id: binding.nodeID)
                        let isReadable = readable.contains(node)
                        return IdentityRole(
                            nodeType: type, nodeId: isReadable ? node.id : nil,
                            nodeName: isReadable ? nodes.names[node] : nil, roleId: binding.roleID,
                            roleName: roleNames.displayName(forRoleID: binding.roleID))
                    }
                    .sorted { ($0.nodeName ?? "~", $0.roleName) < ($1.nodeName ?? "~", $1.roleName) },
                policies: policies.byPrincipal[candidate.id] ?? [],
                spiffeIds: candidate.spiffeIDs,
                certificateSpiffeId: candidate.certificateSPIFFEID,
                certificateNameOutdated: candidate.certificateSPIFFEID.map {
                    SPIFFEIdentity(uri: $0)?.trustDomain != trustDomain
                } ?? false,
                guestIdentityEnabled: candidate.guestIdentityEnabled,
                guestIdentityObservation: candidate.guestIdentityObservation, createdAt: candidate.createdAt)
        }
        return IdentityListResponse(
            items: items, total: ranked.count, limit: paging.limit, offset: paging.offset, counts: counts,
            openPolicies: policies.open)
    }

    /// One identity before anything is known about its roles.
    fileprivate struct Candidate {
        let id: UUID
        let kind: IdentityKind
        let name: String
        var description: String?
        var resourceID: UUID?
        var status: String?
        var projectID: UUID?
        var hostID: UUID?
        var spiffeIDs: [IdentitySPIFFEID]
        var certificateSPIFFEID: String?
        var guestIdentityEnabled: Bool?
        var guestIdentityObservation: GuestIdentityObservation?
        var createdAt: Date?

        func matches(_ search: String) -> Bool {
            ([name, certificateSPIFFEID].compactMap(\.self) + spiffeIDs.map(\.spiffeId))
                .contains { $0.range(of: search, options: .caseInsensitive) != nil }
        }

        func group(hasAccess: Bool) -> IdentityGroup {
            if hasAccess { return .access }
            if certificateSPIFFEID != nil { return .certificate }
            return resourceID == nil ? .unused : .idle
        }
    }

    /// The organization, its folders and its projects, which are what roles in it
    /// are given on.
    private struct OrganizationNodes {
        let organizationID: UUID
        let projectIDs: [UUID]
        private(set) var names: [IAMNode: String] = [:]

        init(organizationID: UUID, on db: any Database) async throws {
            guard let organization = try await Organization.find(organizationID, on: db) else {
                throw Abort(.notFound, reason: "Organization not found")
            }
            let folders = try await OrganizationalUnit.query(on: db)
                .filter(\.$organization.$id == organizationID).all()
            let projects = try await Project.all(
                inOrganization: organizationID, folders: folders.compactMap(\.id), on: db)
            self.organizationID = organizationID
            self.projectIDs = projects.compactMap(\.id)
            names[IAMNode(type: .organization, id: organizationID)] = organization.name
            for folder in folders {
                if let id = folder.id { names[IAMNode(type: .organizationalUnit, id: id)] = folder.name }
            }
            for project in projects {
                if let id = project.id { names[IAMNode(type: .project, id: id)] = project.name }
            }
        }
    }

    /// What authored policies permit machines, as far as their text says. A
    /// condition may still rule an identity out, so this errs toward access.
    private struct PermitPolicies {
        private(set) var byPrincipal: [UUID: [IdentityPolicy]] = [:]
        private(set) var open: [String] = []

        init(readable: Set<IAMNode>, on db: any Database) async throws {
            let policies = try await IAMPolicy.query(on: db)
                .filter(\.$enabled == true)
                .filter(\.$effect == IAMPolicyEffect.permit.rawValue)
                .sort(\.$name)
                .all()
            for policy in policies {
                // Text that can't be parsed isn't in the compiled set either.
                guard let id = policy.id,
                    let shape = try? CedarAuthoredPolicyInspector.describe(
                        cedarText: policy.cedarText, policyID: PolicyDescriptor.policyID(id))
                else { continue }
                let isReadable = policy.ownerNode.map(readable.contains) ?? false
                switch shape.principalEntityType {
                case CedarEntityType.user.rawValue, CedarEntityType.group.rawValue:
                    // Machines can't be in a group.
                    continue
                default:
                    if let principal = shape.principalScope {
                        byPrincipal[principal.id, default: []].append(
                            IdentityPolicy(id: isReadable ? id : nil, name: isReadable ? policy.name : nil))
                    } else if isReadable {
                        open.append(policy.name)
                    }
                }
            }
        }
    }

    private func candidates(
        kind: IdentityKind?, nodes: OrganizationNodes, on req: Request
    ) async throws -> [Candidate] {
        var result: [Candidate] = []
        if !nodes.projectIDs.isEmpty {
            if kind == nil || kind == .serviceAccount { result += try await serviceAccounts(in: nodes, on: req) }
            if kind == nil || kind == .vm { result += try await vms(in: nodes, on: req) }
            if kind == nil || kind == .sandbox { result += try await sandboxes(in: nodes, on: req) }
        }
        if kind == nil || kind == .workload {
            let rows = try await WorkloadRegistration.query(on: req.db)
                .filter(\.$kind == .workload)
                .filter(\.$organization.$id == nodes.organizationID)
                .filter(\.$vm.$id == nil)
                .filter(\.$sandbox.$id == nil)
                .all()
            result += try rows.map { row in
                let id = try row.requireID()
                return Candidate(
                    id: id, kind: .workload, name: row.displayName ?? row.spiffeID,
                    spiffeIDs: [IdentitySPIFFEID(registrationId: id, spiffeId: row.spiffeID)],
                    createdAt: row.createdAt)
            }
        }
        return result
    }

    private func serviceAccounts(in nodes: OrganizationNodes, on req: Request) async throws -> [Candidate] {
        let accounts = try await ServiceAccount.query(on: req.db)
            .filter(\.$project.$id ~~ nodes.projectIDs).all()
        let readable = try await req.canFilter(
            "serviceaccount:read", on: accounts.compactMap(\.id).map { IAMNode(type: .serviceAccount, id: $0) })
        let ids = accounts.compactMap(\.id).filter { readable.contains(IAMNode(type: .serviceAccount, id: $0)) }

        var spiffeIDs: [UUID: [IdentitySPIFFEID]] = [:]
        for chunk in chunks(of: ids) {
            let rows = try await WorkloadRegistration.query(on: req.db)
                .filter(\.$serviceAccount.$id ~~ chunk).sort(\.$spiffeID).all()
            for row in rows {
                guard let accountID = row.$serviceAccount.id, let id = row.id else { continue }
                spiffeIDs[accountID, default: []].append(
                    IdentitySPIFFEID(registrationId: id, spiffeId: row.spiffeID))
            }
        }
        let visible = Set(ids)
        return accounts.compactMap { account -> Candidate? in
            guard let id = account.id, visible.contains(id) else { return nil }
            return Candidate(
                id: id, kind: .serviceAccount, name: account.name,
                description: account.accountDescription.isEmpty ? nil : account.accountDescription,
                projectID: account.$project.id, spiffeIDs: spiffeIDs[id] ?? [], createdAt: account.createdAt)
        }
    }

    /// Only the columns that the list shows are read: a VM's row also holds its
    /// user data and telemetry.
    private func vms(in nodes: OrganizationNodes, on req: Request) async throws -> [Candidate] {
        let vms = try await VM.query(on: req.db)
            .filter(\.$project.$id ~~ nodes.projectIDs)
            .field(\.$id).field(\.$name).field(\.$project.$id).field(\.$hypervisorId).field(\.$status)
            .field(\.$guestIdentityEnabled).field(\.$guestIdentityObservation).field(\.$createdAt)
            .all()
        let readable = try await req.canFilter(
            "vm:read", on: vms.compactMap(\.id).map { IAMNode(type: .virtualMachine, id: $0) })
        let visible = vms.filter { vm in
            vm.id.map { readable.contains(IAMNode(type: .virtualMachine, id: $0)) } ?? false
        }
        let registrations = try await GuestIdentity.registrations(forVMs: visible.compactMap(\.id), on: req.db)
        return visible.compactMap { vm -> Candidate? in
            guard let id = vm.id, let registration = registrations[id] else { return nil }
            return Candidate(
                registration, kind: .vm, name: vm.name, resourceID: id, status: vm.status.protocolValue,
                projectID: vm.$project.id, hostID: vm.hypervisorId.flatMap(UUID.init(uuidString:)),
                guestIdentityEnabled: vm.guestIdentityEnabled,
                guestIdentityObservation: vm.guestIdentityObservation, createdAt: vm.createdAt)
        }
    }

    private func sandboxes(in nodes: OrganizationNodes, on req: Request) async throws -> [Candidate] {
        let sandboxes = try await Sandbox.query(on: req.db)
            .filter(\.$project.$id ~~ nodes.projectIDs)
            .field(\.$id).field(\.$name).field(\.$project.$id).field(\.$hypervisorId).field(\.$status)
            .field(\.$createdAt)
            .all()
        let readable = try await req.canFilter(
            "sandbox:read", on: sandboxes.compactMap(\.id).map { IAMNode(type: .sandbox, id: $0) })
        let visible = sandboxes.filter { sandbox in
            sandbox.id.map { readable.contains(IAMNode(type: .sandbox, id: $0)) } ?? false
        }
        let registrations = try await GuestIdentity.registrations(
            forSandboxes: visible.compactMap(\.id), on: req.db)
        return visible.compactMap { sandbox -> Candidate? in
            guard let id = sandbox.id, let registration = registrations[id] else { return nil }
            return Candidate(
                registration, kind: .sandbox, name: sandbox.name, resourceID: id, status: sandbox.status.protocolValue,
                projectID: sandbox.$project.id, hostID: sandbox.hypervisorId.flatMap(UUID.init(uuidString:)),
                createdAt: sandbox.createdAt)
        }
    }

    private func bindings(
        of candidates: [Candidate], on db: any Database
    ) async throws -> [UUID: [RoleBinding]] {
        var result: [UUID: [RoleBinding]] = [:]
        for chunk in chunks(of: candidates.map(\.id)) {
            let rows = try await RoleBinding.query(on: db)
                .filter(
                    \.$principalType
                        ~~ [IAMPrincipalType.workload.rawValue, IAMPrincipalType.serviceAccount.rawValue]
                )
                .filter(\.$principalID ~~ chunk)
                .active()
                .all()
            for row in rows { result[row.principalID, default: []].append(row) }
        }
        return result
    }

    private func readableHostNames(_ ids: [UUID], on req: Request) async throws -> [UUID: String] {
        let ids = Set(ids)
        guard !ids.isEmpty else { return [:] }
        let agents = try await Agent.query(on: req.db).filter(\.$id ~~ ids).all()
        // A host of the platform itself is decided on the platform, as in
        // `AgentController`.
        let scoped = agents.filter { $0.organizationScope != nil }.compactMap(\.id)
        let readable = try await req.canFilter("agent:read", on: scoped.map { IAMNode(type: .agent, id: $0) })
        let readsPlatform =
            scoped.count < agents.count ? try await req.can("agent:read", on: .platform) : false
        var names: [UUID: String] = [:]
        for agent in agents {
            guard let id = agent.id else { continue }
            let visible =
                agent.organizationScope == nil
                ? readsPlatform : readable.contains(IAMNode(type: .agent, id: id))
            if visible { names[id] = agent.name }
        }
        return names
    }

    private func chunks(of ids: [UUID]) -> [ArraySlice<UUID>] {
        stride(from: 0, to: ids.count, by: 1000).map { ids[$0..<min($0 + 1000, ids.count)] }
    }

    // MARK: - Issuers

    /// GET /api/organizations/:organizationID/workload-identities/issuer
    func issuer(req: Request) async throws -> IssuerResponse {
        let organizationID = try await authorizedOrganizationID(req)
        let nodes = try await OrganizationNodes(organizationID: organizationID, on: req.db)
        let domain = try await OrgTrustDomain.query(on: req.db)
            .filter(\.$organizationID == organizationID).filter(\.$phase == .active).first()

        // Counted like the list: only guests the caller can read.
        var guests: [IAMNode] = []
        if !nodes.projectIDs.isEmpty {
            guests += try await WorkloadRegistration.query(on: req.db)
                .join(VM.self, on: \WorkloadRegistration.$vm.$id == \VM.$id)
                .filter(VM.self, \.$project.$id ~~ nodes.projectIDs)
                .filter(\.$certificateIssuanceEnabled == true)
                .all().compactMap(\.$vm.id).map { IAMNode(type: .virtualMachine, id: $0) }
            guests += try await WorkloadRegistration.query(on: req.db)
                .join(Sandbox.self, on: \WorkloadRegistration.$sandbox.$id == \Sandbox.$id)
                .filter(Sandbox.self, \.$project.$id ~~ nodes.projectIDs)
                .filter(\.$certificateIssuanceEnabled == true)
                .all().compactMap(\.$sandbox.id).map { IAMNode(type: .sandbox, id: $0) }
        }
        let vms = try await req.canFilter("vm:read", on: guests.filter { $0.type == .virtualMachine })
        let sandboxes = try await req.canFilter("sandbox:read", on: guests.filter { $0.type == .sandbox })
        return IssuerResponse(
            available: !(req.application.guestCertificateAuthority is UnconfiguredCertificateAuthority),
            trustDomain: domain?.trustDomain, bundlePem: domain?.bundlePEM,
            guests: vms.count + sandboxes.count)
    }

    /// GET /api/workload-identity/hosts, for system administrators: a host can
    /// run the guests of any organization.
    func hosts(req: Request) async throws -> [HostResponse] {
        try await req.requirePlatformAction("platform:readWorkloadIdentities")
        guard let sql = req.db as? any SQLDatabase else { throw Abort(.internalServerError) }
        struct Row: Decodable {
            let host: String
            let guests: Int
            let certificates: Int
        }
        let rows = try await sql.raw(
            """
            SELECT guest.hypervisor_id AS host, count(*)::int AS guests,
                (count(*) FILTER (WHERE registration.certificate_issuance_enabled))::int AS certificates
            FROM workload_registrations AS registration
            JOIN (
                SELECT id, hypervisor_id FROM vms
                UNION ALL
                SELECT id, hypervisor_id FROM sandboxes
            ) AS guest ON guest.id = COALESCE(registration.vm_id, registration.sandbox_id)
            WHERE guest.hypervisor_id IS NOT NULL
            GROUP BY guest.hypervisor_id
            """
        ).all(decoding: Row.self)
        let countsByHost = Dictionary(uniqueKeysWithValues: rows.map { ($0.host.lowercased(), $0) })

        let instant = try await ClusterClock.read(on: req.db)
        return try await Agent.query(on: req.db).sort(\.$name).all().map { agent in
            let id = try agent.requireID()
            let counts = countsByHost[id.uuidString.lowercased()]
            return HostResponse(
                id: id, name: agent.name, status: agent.statusBasedOnHeartbeat(at: instant),
                guests: counts?.guests ?? 0, certificates: counts?.certificates ?? 0,
                health: agent.guestCertificateHealth)
        }
    }

    private func authorizedOrganizationID(_ req: Request) async throws -> UUID {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        try await OrganizationAccessService.requireOrganizationAction(
            "iam:readPolicy", organizationID: organizationID, on: req)
        return organizationID
    }
}

extension OrganizationWorkloadIdentityController.Candidate {
    fileprivate init(
        _ registration: GuestIdentity.RegistrationReference,
        kind: OrganizationWorkloadIdentityController.IdentityKind, name: String, resourceID: UUID, status: String,
        projectID: UUID, hostID: UUID?, guestIdentityEnabled: Bool? = nil,
        guestIdentityObservation: GuestIdentityObservation? = nil, createdAt: Date?
    ) {
        self.init(
            id: registration.principalID, kind: kind, name: name, resourceID: resourceID, status: status,
            projectID: projectID, hostID: hostID,
            spiffeIDs: [.init(registrationId: registration.principalID, spiffeId: registration.spiffeID)],
            certificateSPIFFEID: registration.certificateSPIFFEID, guestIdentityEnabled: guestIdentityEnabled,
            guestIdentityObservation: guestIdentityObservation, createdAt: createdAt)
    }
}
