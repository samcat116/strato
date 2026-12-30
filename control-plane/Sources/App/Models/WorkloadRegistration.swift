import Fluent
import Foundation
import Vapor

/// What a registered SPIFFE ID names (issue #491).
enum WorkloadRegistrationKind: String, Codable, CaseIterable, Sendable {
    /// A hypervisor-node agent. The registry row records the agent *name*
    /// (the SPIFFE path's identity, and `agents.name`): the agent row itself
    /// is created on first WebSocket connect, which can postdate enrollment.
    case agent
    /// A workload that authenticates as a `ServiceAccount` principal.
    case serviceAccount = "service_account"
    /// A directly registered customer workload with no service account behind
    /// it: the registration row itself is the principal
    /// (`IAMPrincipalType.workload`, principal id = row id).
    case workload
}

/// The workload registry (issue #491): one row per registered SPIFFE ID,
/// mapping it to the principal it names.
///
/// Rows arrive from three places: an agent registers itself at the mTLS edge on
/// first connect, an operator registers a service account's or a customer
/// workload's identity through the registration APIs, and — since STR-55 —
/// every VM is given one in its own create transaction, naming
/// `spiffe://<trust-domain>/vm/<vm-id>`; since STR-166 every sandbox likewise
/// gets `spiffe://<trust-domain>/sandbox/<sandbox-id>`.
///
/// The SPIFFE ID is a **lookup key** and nothing more — no roles or claims
/// are ever parsed out of an SVID (docs/architecture/iam.md: "identity names
/// the principal; it never carries authorization"). What a registered
/// identity may do is answered by `role_bindings` against the principal this
/// row resolves to.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class WorkloadRegistration: Model, Content, @unchecked Sendable {
    static let schema = "workload_registrations"

    @ID(key: .id)
    var id: UUID?

    /// The full SPIFFE URI (`spiffe://<trust-domain>/<path>`), unique across
    /// the registry: one identity, one principal.
    @Field(key: "spiffe_id")
    var spiffeID: String

    @Enum(key: "kind")
    var kind: WorkloadRegistrationKind

    /// For `kind == .agent`: the agent name the identity belongs to.
    @OptionalField(key: "agent_name")
    var agentName: String?

    /// For `kind == .serviceAccount`: the account this identity
    /// authenticates as. Cascade-deleted with the account.
    @OptionalParent(key: "service_account_id")
    var serviceAccount: ServiceAccount?

    /// For `kind == .workload`: the organization the registration is scoped
    /// to. Purely administrative scoping — it grants no access; the principal
    /// is *not* an org member (machine principals hold nothing by
    /// membership).
    @OptionalParent(key: "organization_id")
    var organization: Organization?

    /// For `kind == .workload`: the VM whose instance identity this is
    /// (STR-55). Set on every VM at create time and nil on every other
    /// registration, so `vm_id != nil` is what discriminates a VM-owned row —
    /// there is no fourth `WorkloadRegistrationKind`.
    ///
    /// Cascade-deleted with the VM, which is why
    /// `ResourceBindingCleanup.cascadingPrincipals` names `.virtualMachine`:
    /// the bindings this principal *holds* are orphaned by that cascade and
    /// have to be swept before it.
    @OptionalParent(key: "vm_id")
    var vm: VM?

    /// For `kind == .workload`: the sandbox whose instance identity this is
    /// (STR-166), the twin of ``vm``. Set on every sandbox at create time —
    /// forks included, each under its *own* id (STR-173) — and nil on every
    /// other registration. A database check keeps it and `vm_id` mutually
    /// exclusive, so one row never names two guests.
    ///
    /// Cascade-deleted with the sandbox, which is why
    /// `ResourceBindingCleanup.cascadingPrincipals` names `.sandbox`.
    @OptionalParent(key: "sandbox_id")
    var sandbox: Sandbox?

    /// Whether this guest may be issued X.509 certificates right now (STR-167).
    /// Off by default, and switchable for the guest's whole life. It says
    /// nothing about the registration itself, which exists either way.
    @Field(key: "certificate_issuance_enabled")
    var certificateIssuanceEnabled: Bool

    /// The SPIFFE ID in this guest's certificates, in its *organization's* trust
    /// domain. `spiffeID` stays the platform-domain name that JWT-SVIDs carry
    /// and that authenticates to Strato's API. Written when issuance is first
    /// turned on.
    @OptionalField(key: "certificate_spiffe_id")
    var certificateSPIFFEID: String?

    /// Operator-facing label for `kind == .workload` registrations.
    @OptionalField(key: "display_name")
    var displayName: String?

    @OptionalField(key: "created_by")
    var createdBy: UUID?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        spiffeID: String,
        kind: WorkloadRegistrationKind,
        agentName: String? = nil,
        serviceAccountID: UUID? = nil,
        organizationID: UUID? = nil,
        displayName: String? = nil,
        createdBy: UUID? = nil,
        vmID: UUID? = nil,
        sandboxID: UUID? = nil
    ) {
        self.id = id
        self.spiffeID = spiffeID
        self.kind = kind
        self.agentName = agentName
        self.$serviceAccount.id = serviceAccountID
        self.$organization.id = organizationID
        self.displayName = displayName
        self.createdBy = createdBy
        self.$vm.id = vmID
        self.$sandbox.id = sandboxID
        self.certificateIssuanceEnabled = false
    }

    /// The organization this principal is in now. A guest is where its project
    /// is, which can have moved to another organization since the row was
    /// written; anything else is where it was registered.
    func currentOrganizationID(on db: any Database) async throws -> UUID? {
        guard $vm.id != nil || $sandbox.id != nil else { return $organization.id }
        guard let projectID = try await currentProjectID(on: db),
            let project = try await Project.find(projectID, on: db)
        else { return nil }
        return try await project.getRootOrganizationId(on: db)
    }

    /// ``currentOrganizationID(on:)`` for a page of rows at once, by row id. A
    /// service account counts as part of its project here. Agents are absent.
    static func currentOrganizationIDs(
        of rows: [WorkloadRegistration], on db: any Database
    ) async throws -> [UUID: UUID] {
        let vmProjects = try await VM.query(on: db)
            .filter(\.$id ~~ rows.compactMap { $0.$vm.id }).field(\.$id).field(\.$project.$id).all()
            .map { (try $0.requireID(), $0.$project.id) }
        let sandboxProjects = try await Sandbox.query(on: db)
            .filter(\.$id ~~ rows.compactMap { $0.$sandbox.id }).field(\.$id).field(\.$project.$id).all()
            .map { (try $0.requireID(), $0.$project.id) }
        let accountProjects = try await ServiceAccount.query(on: db)
            .filter(\.$id ~~ rows.compactMap { $0.$serviceAccount.id }).field(\.$id).field(\.$project.$id).all()
            .map { (try $0.requireID(), $0.$project.id) }
        let projectOfOwner = Dictionary(
            vmProjects + sandboxProjects + accountProjects, uniquingKeysWith: { first, _ in first })

        let projects = try await Project.query(on: db)
            .filter(\.$id ~~ Set(projectOfOwner.values)).with(\.$organizationalUnit).all()
        let organizationOfProject = Dictionary(
            uniqueKeysWithValues: try projects.compactMap { project in
                try (project.$organization.id ?? project.organizationalUnit?.$organization.id)
                    .map { (try project.requireID(), $0) }
            })

        var result: [UUID: UUID] = [:]
        for row in rows {
            if let owner = row.$vm.id ?? row.$sandbox.id ?? row.$serviceAccount.id {
                result[try row.requireID()] = projectOfOwner[owner].flatMap { organizationOfProject[$0] }
            } else {
                result[try row.requireID()] = row.$organization.id
            }
        }
        return result
    }

    /// The project of the VM or sandbox behind it. Nil for any other workload.
    func currentProjectID(on db: any Database) async throws -> UUID? {
        if let vmID = $vm.id {
            return try await VM.query(on: db).filter(\.$id == vmID).field(\.$id).field(\.$project.$id)
                .first()?.$project.id
        }
        guard let sandboxID = $sandbox.id else { return nil }
        return try await Sandbox.query(on: db).filter(\.$id == sandboxID).field(\.$id).field(\.$project.$id)
            .first()?.$project.id
    }
}
