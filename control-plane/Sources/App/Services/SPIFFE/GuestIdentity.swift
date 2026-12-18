import Fluent
import Foundation
import Vapor

/// The SPIFFE identity a guest VM (STR-55) or sandbox (STR-166) is registered
/// under.
///
/// Composition and lookup only: this type says what a VM's identity *is*, never
/// what it may do. The URI is a lookup key into `workload_registrations`
/// (`docs/architecture/iam.md`: "identity names the principal; it never carries
/// authorization"), and the row it keys holds no role bindings until an operator
/// writes one — which is why every VM gets a registration unconditionally rather
/// than behind a per-VM switch. A principal with no bindings authenticates and
/// authorizes nothing, so the switch would be a second lock on a door the
/// authorization model already holds shut.
enum GuestIdentity {

    /// The registry fields a VM response needs to name its instance-identity
    /// principal. The row id is the IAM principal id; the SPIFFE URI is only
    /// its authentication lookup key.
    struct RegistrationReference: Sendable {
        let principalID: UUID
        let spiffeID: String
    }

    /// The guest-VM SPIFFE namespace (`docs/architecture/guest-identity.md`).
    ///
    /// Refused by `WorkloadRegistry.validateRegistrable` so registration API
    /// callers cannot squat on a VM identity. The minting path below deliberately
    /// does *not* route through that validator: its contract is validating a URI
    /// **supplied to a registration API**, while this URI is composed by the VM
    /// lifecycle that owns the reserved namespace.
    static let vmPathPrefix = "/vm/"

    /// `/vm/<vm-id>`, the id **lowercased**.
    ///
    /// The spelling is fixed here, once, because changing it later invalidates
    /// every SVID ever issued under it. Lowercase for three reasons:
    ///
    /// * The path is matched by **exact string** on the way back in —
    ///   `WorkloadRegistry.resolve` filters `spiffe_id` for equality, and
    ///   `JWTSVIDAuthenticator` hands it a token's `sub` verbatim. Two spellings
    ///   of one identity is a lookup key that misses.
    /// * It is the house spelling for every identifier derived from a UUID:
    ///   Cedar entity ids (`CedarEntityUID`), role and policy descriptors, and
    ///   every OVN name the agent builds.
    /// * The authority half is already lowercase —
    ///   `OrgTrustDomain.trustDomain(forOrganization:)` lowercases the whole
    ///   domain because SPIFFE requires it — so an uppercase `uuidString` would
    ///   make the URI half-and-half.
    static func path(forVM vmID: UUID) -> String {
        "\(vmPathPrefix)\(vmID.uuidString.lowercased())"
    }

    /// The full URI for a VM's identity.
    ///
    /// Built through `SPIFFEIdentity` rather than by interpolation so the
    /// leading-slash rule stays in the one place that already owns it.
    static func spiffeID(forVM vmID: UUID, trustDomain: String) -> String {
        SPIFFEIdentity(trustDomain: trustDomain, path: path(forVM: vmID)).uri
    }

    /// The trust domain a guest of `organizationID` is minted into.
    ///
    /// The predicate mirrors `DatabaseOrgTrustDomainSource.loadOrgTrustDomains`
    /// exactly — the feature flag, `phase == .active`, and a cached bundle — and
    /// that is not duplication to be tidied away. That source decides which
    /// domains the control plane will *accept* identities from; a VM minted into
    /// a domain it rejects would hold an identity its own control plane refuses
    /// to authenticate. The two must move together.
    ///
    /// Falling back to the platform domain is a **degraded** mode, not an
    /// equivalent one (`docs/architecture/guest-identity.md`, "Naming"): every
    /// tenant's guests are then issued under the one CA that also signs Strato's
    /// own infrastructure. It is the only option while per-org trust domains
    /// ship dark, and the fallback is deliberate rather than a failure.
    ///
    /// The choice is made **once**, when the row is written, and the resulting
    /// URI never moves. Turning `SPIRE_ORG_TRUST_DOMAINS_ENABLED` on later
    /// leaves existing VMs on the platform domain; re-issuing them is a
    /// migration of its own, not something this resolver does behind an
    /// operator's back.
    static func trustDomain(
        forOrganization organizationID: UUID?,
        configuration: ControlPlaneConfiguration,
        on db: any Database
    ) async throws -> String {
        let platform = configuration.requiredString(.spireTrustDomain)
        guard configuration.bool(.spireOrgTrustDomainsEnabled) == true, let organizationID else {
            return platform
        }

        guard
            let row = try await OrgTrustDomain.query(on: db)
                .filter(\.$organizationID == organizationID)
                .filter(\.$phase == .active)
                .first(),
            row.acceptsIdentities
        else { return platform }

        return row.trustDomain
    }

    /// Create the registry row that makes a VM a principal.
    ///
    /// Call inside the VM's create transaction: the identity and the VM commit
    /// together or not at all, so there is no window in which a VM exists
    /// without one.
    ///
    /// No `display_name` is stored. An operator-facing label for a VM-owned row
    /// is the VM's *current* name, and the row dies with the VM — so a stored
    /// copy would have no independent lifetime and nothing but decay to offer:
    /// after a rename the registry listing, which is exactly where someone goes
    /// to answer "which VM is this?", would show the old one. `vm_id` is right
    /// there, so the label is hydrated at read time instead
    /// (`WorkloadRegistrationController.list`). Absent beats stale as a failure
    /// mode for a read path that forgets.
    @discardableResult
    static func register(
        vmID: UUID,
        organizationID: UUID?,
        createdBy: UUID?,
        configuration: ControlPlaneConfiguration,
        on db: any Database
    ) async throws -> WorkloadRegistration {
        let trustDomain = try await trustDomain(
            forOrganization: organizationID, configuration: configuration, on: db)
        let registration = WorkloadRegistration(
            spiffeID: spiffeID(forVM: vmID, trustDomain: trustDomain),
            kind: .workload,
            organizationID: organizationID,
            createdBy: createdBy,
            vmID: vmID
        )
        try await registration.save(on: db)
        return registration
    }

    /// Convenience for focused tests whose subject is registration rather than
    /// control-plane configuration. Production supplies the immutable startup
    /// snapshot through the overload above.
    @discardableResult
    static func register(
        vmID: UUID,
        organizationID: UUID?,
        createdBy: UUID?,
        on db: any Database
    ) async throws -> WorkloadRegistration {
        let registration = WorkloadRegistration(
            spiffeID: spiffeID(forVM: vmID, trustDomain: PlatformTrustDomain.current),
            kind: .workload,
            organizationID: organizationID,
            createdBy: createdBy,
            vmID: vmID
        )
        try await registration.save(on: db)
        return registration
    }

    /// The current names of a set of VMs, for hydrating registry labels.
    /// Chunked and batched for the same reason `spiffeIDs(forVMs:on:)` is.
    static func names(forVMs vmIDs: [UUID], on db: any Database) async throws -> [UUID: String] {
        guard !vmIDs.isEmpty else { return [:] }

        var result: [UUID: String] = [:]
        for start in stride(from: 0, to: vmIDs.count, by: lookupChunkSize) {
            let chunk = Array(vmIDs[start..<min(start + lookupChunkSize, vmIDs.count)])
            let rows = try await VM.query(on: db).filter(\.$id ~~ chunk).all()
            for row in rows {
                guard let vmID = row.id else { continue }
                result[vmID] = row.name
            }
        }
        return result
    }

    /// `IN` lists are bounded: Postgres refuses a statement with more than
    /// 65535 bind parameters and plans a long list poorly well before that.
    /// Both callers of `spiffeIDs(forVMs:on:)` size their list by *VM count* —
    /// the sync assembly by an agent's whole guest population, the list endpoint
    /// by everything the caller can read — so the chunking lives here rather
    /// than being repeated, or forgotten, at each call site.
    /// (`RoleBindingService` bounds its own sweeps the same way.)
    private static let lookupChunkSize = 1000

    /// The instance-identity registrations of a set of VMs.
    ///
    /// The batched form is the only one the VM list may use: it runs over every
    /// VM in scope, so a per-VM lookup there is a fleet-wide load multiplier
    /// rather than a per-VM cost. A VM missing from the result has no
    /// registration — an administrator revoked it — and is vended no identity.
    static func registrations(
        forVMs vmIDs: [UUID], on db: any Database
    ) async throws -> [UUID: RegistrationReference] {
        guard !vmIDs.isEmpty else { return [:] }

        var result: [UUID: RegistrationReference] = [:]
        for start in stride(from: 0, to: vmIDs.count, by: lookupChunkSize) {
            let chunk = Array(vmIDs[start..<min(start + lookupChunkSize, vmIDs.count)])
            let rows = try await WorkloadRegistration.query(on: db)
                .filter(\.$vm.$id ~~ chunk)
                .all()
            for row in rows {
                guard let vmID = row.$vm.id, let principalID = row.id else { continue }
                result[vmID] = RegistrationReference(
                    principalID: principalID, spiffeID: row.spiffeID)
            }
        }
        return result
    }

    /// The SPIFFE IDs of a set of VMs, for desired-state assembly and other
    /// callers that do not need the principal id.
    static func spiffeIDs(forVMs vmIDs: [UUID], on db: any Database) async throws -> [UUID: String] {
        try await registrations(forVMs: vmIDs, on: db).mapValues(\.spiffeID)
    }

    /// One VM's registration reference. Nil after an administrator revokes
    /// the identity through the one-way registry deletion surface.
    static func registration(
        forVM vmID: UUID, on db: any Database
    ) async throws -> RegistrationReference? {
        try await registrations(forVMs: [vmID], on: db)[vmID]
    }

    /// One VM's SPIFFE ID, for the single-resource endpoints. Nil when the VM
    /// has no registration.
    static func spiffeID(forVM vmID: UUID, on db: any Database) async throws -> String? {
        try await registration(forVM: vmID, on: db)?.spiffeID
    }

    // MARK: - Sandboxes (STR-166)

    /// The guest-sandbox SPIFFE namespace, `/vm/`'s twin
    /// (`docs/architecture/guest-identity.md`, "Naming"). Reserved in
    /// `WorkloadRegistry.validateRegistrable` (STR-165) for the same reason.
    static let sandboxPathPrefix = "/sandbox/"

    /// `/sandbox/<sandbox-id>`, the id lowercased for every reason
    /// ``path(forVM:)`` gives.
    static func path(forSandbox sandboxID: UUID) -> String {
        "\(sandboxPathPrefix)\(sandboxID.uuidString.lowercased())"
    }

    static func spiffeID(forSandbox sandboxID: UUID, trustDomain: String) -> String {
        SPIFFEIdentity(trustDomain: trustDomain, path: path(forSandbox: sandboxID)).uri
    }

    /// Create the registry row that makes a sandbox a principal.
    ///
    /// The VM rule, unchanged: called inside the sandbox's create transaction,
    /// unconditionally, with no stored label. Unconditional because a
    /// registration carries no grants — `docs/architecture/iam.md`, "Identity
    /// is not opt-in per VM" — and that argument does not depend on the kind of
    /// guest.
    ///
    /// **A fork is a create** (STR-173). `POST /api/sandboxes` with
    /// `restoreFrom` runs this with the *fork's* freshly drawn id, so a fork is
    /// a new principal from its first committed instant: it gets its own row,
    /// its own SPIFFE ID, and none of the bindings its source's principal
    /// holds. Nothing here takes a source sandbox, and nothing should — an
    /// identity is the one thing a fork must never inherit.
    @discardableResult
    static func register(
        sandboxID: UUID,
        organizationID: UUID?,
        createdBy: UUID?,
        configuration: ControlPlaneConfiguration,
        on db: any Database
    ) async throws -> WorkloadRegistration {
        let trustDomain = try await trustDomain(
            forOrganization: organizationID, configuration: configuration, on: db)
        let registration = WorkloadRegistration(
            spiffeID: spiffeID(forSandbox: sandboxID, trustDomain: trustDomain),
            kind: .workload,
            organizationID: organizationID,
            createdBy: createdBy,
            sandboxID: sandboxID
        )
        try await registration.save(on: db)
        return registration
    }

    /// The instance-identity registrations of a set of sandboxes, batched and
    /// chunked like ``registrations(forVMs:on:)``. A sandbox missing from the
    /// result has no registration: an administrator revoked it.
    static func registrations(
        forSandboxes sandboxIDs: [UUID], on db: any Database
    ) async throws -> [UUID: RegistrationReference] {
        guard !sandboxIDs.isEmpty else { return [:] }

        var result: [UUID: RegistrationReference] = [:]
        for start in stride(from: 0, to: sandboxIDs.count, by: lookupChunkSize) {
            let chunk = Array(sandboxIDs[start..<min(start + lookupChunkSize, sandboxIDs.count)])
            let rows = try await WorkloadRegistration.query(on: db)
                .filter(\.$sandbox.$id ~~ chunk)
                .all()
            for row in rows {
                guard let sandboxID = row.$sandbox.id, let principalID = row.id else { continue }
                result[sandboxID] = RegistrationReference(
                    principalID: principalID, spiffeID: row.spiffeID)
            }
        }
        return result
    }

    static func registration(
        forSandbox sandboxID: UUID, on db: any Database
    ) async throws -> RegistrationReference? {
        try await registrations(forSandboxes: [sandboxID], on: db)[sandboxID]
    }

    /// The current names of a set of sandboxes, for hydrating registry labels
    /// exactly as ``names(forVMs:on:)`` does for VMs.
    static func names(forSandboxes sandboxIDs: [UUID], on db: any Database) async throws -> [UUID: String] {
        guard !sandboxIDs.isEmpty else { return [:] }

        var result: [UUID: String] = [:]
        for start in stride(from: 0, to: sandboxIDs.count, by: lookupChunkSize) {
            let chunk = Array(sandboxIDs[start..<min(start + lookupChunkSize, sandboxIDs.count)])
            let rows = try await Sandbox.query(on: db).filter(\.$id ~~ chunk).all()
            for row in rows {
                guard let sandboxID = row.id else { continue }
                result[sandboxID] = row.name
            }
        }
        return result
    }

    /// Registry labels for a mixed set of guest-owned rows: the VM's or the
    /// sandbox's *current* name, keyed by registration id. Rows that name no
    /// guest are absent and fall back to their stored label at the call site.
    static func guestNames(
        for registrations: [WorkloadRegistration], on db: any Database
    ) async throws -> [UUID: String] {
        let vmNames = try await names(forVMs: registrations.compactMap { $0.$vm.id }, on: db)
        let sandboxNames = try await names(
            forSandboxes: registrations.compactMap { $0.$sandbox.id }, on: db)
        var result: [UUID: String] = [:]
        for row in registrations {
            guard let id = row.id else { continue }
            if let name = row.$vm.id.flatMap({ vmNames[$0] }) ?? row.$sandbox.id.flatMap({ sandboxNames[$0] }) {
                result[id] = name
            }
        }
        return result
    }
}
