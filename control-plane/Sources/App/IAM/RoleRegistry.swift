import Foundation

// IAM phase 1 (issue #477): the engine-independent role model — the bindings
// vocabulary the Cedar-based evaluator consumes (see
// docs/architecture/iam.md).

/// The kinds of principal a role binding can name.
///
/// `serviceAccount` and `workload` are the machine principals of the workload
/// registry (issue #491): a service account is a durable, project-scoped
/// principal that SPIFFE identities authenticate *as*; a `workload` is a
/// directly registered SPIFFE identity (`workload_registrations` row) with no
/// service account behind it. Machines can be in groups (#2007) but are never
/// members of an organization, so every grant they have is a listable binding of
/// their own or of a group.
enum IAMPrincipalType: String, Codable, Sendable, CaseIterable {
    case user
    case group
    case serviceAccount = "service_account"
    case workload
    /// Everyone in one organization who carries a label (#2010). Only a policy
    /// names one, by `LabelTerm.principal(in:)`: there is no row with that ID.
    case label

    /// The table whose rows this principal type names — the model's own
    /// `schema`, the same contract `IAMNodeType.table` carries and for the
    /// same reason: `ResourceBindingCleanup`'s tests hold the declared
    /// cascading principals against the real foreign keys, and a principal
    /// table that cascades away with a container strands its bindings exactly
    /// as a node table does.
    var table: String? {
        switch self {
        case .user: return User.schema
        case .group: return Group.schema
        case .serviceAccount: return ServiceAccount.schema
        case .workload: return WorkloadRegistration.schema
        case .label: return nil
        }
    }
}

/// A typed principal reference — the subject of an authorization check.
///
/// Groups are deliberately representable (they are binding subjects) but are
/// never *request* principals: a group does not act, its members do.
struct IAMPrincipal: Hashable, Sendable {
    let type: IAMPrincipalType
    let id: UUID

    static func user(_ id: UUID) -> IAMPrincipal { IAMPrincipal(type: .user, id: id) }
    static func serviceAccount(_ id: UUID) -> IAMPrincipal { IAMPrincipal(type: .serviceAccount, id: id) }
    static func workload(_ id: UUID) -> IAMPrincipal { IAMPrincipal(type: .workload, id: id) }

    /// The request principal for a binding subject, or nil for a group — the
    /// gate that keeps groups out of the evaluator. A group does not act (its
    /// members do, through their group parent edges), and the compiled schema
    /// declares no request environment for it. The same goes for a label.
    static func requestPrincipal(type: IAMPrincipalType, id: UUID) -> IAMPrincipal? {
        guard type != .group, type != .label else { return nil }
        return IAMPrincipal(type: type, id: id)
    }

    /// The decision-log subject string. Users keep the bare UUID the log has
    /// always recorded; other principal types are disambiguated with their
    /// type (`service_account:<uuid>`), which cannot collide with a UUID.
    var subject: String {
        type == .user ? id.uuidString : "\(type.rawValue):\(id.uuidString)"
    }
}

// In an extension, so that the memberwise initializer stays.
extension IAMPrincipal {
    /// Reads a service account or workload back from `subject`. Nil for a user
    /// and for anything else a retained decision may hold.
    init?(machineSubject subject: String) {
        let parts = subject.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let type = IAMPrincipalType(rawValue: String(parts[0])),
            type == .serviceAccount || type == .workload, let id = UUID(uuidString: String(parts[1]))
        else { return nil }
        self.init(type: type, id: id)
    }
}

/// The tree nodes a role binding can attach to: the org hierarchy plus any
/// individual resource. Raw values are the wire resource-type names (also the
/// legacy check vocabulary's resource types).
enum IAMNodeType: String, Codable, Sendable, CaseIterable {
    case organization
    case organizationalUnit = "organizational_unit"
    case project
    case virtualMachine = "virtual_machine"
    case sandbox
    case image
    case network
    case floatingIP = "floating_ip"
    case loadBalancer = "load_balancer"
    /// An S3 bucket (#1678).
    case bucket
    case securityGroup = "security_group"
    /// A DNS zone (issue #770) — a project-scoped resource, like a network.
    case dnsZone = "dns_zone"
    /// An authored DNS record. Unlike the snapshot types, whose container is
    /// the project because they only *reference* their parent resource, a
    /// record's container really is its zone: it cannot exist without one, and
    /// delegating a zone must carry its records with it.
    case dnsRecord = "dns_record"
    case volume
    case volumeSnapshot = "volume_snapshot"
    case sandboxSnapshot = "sandbox_snapshot"
    /// A full-VM checkpoint (issue #564) — RAM + device state, distinct from
    /// the disk-only `volumeSnapshot`.
    case vmSnapshot = "vm_snapshot"
    /// Org/folder-scoped infrastructure. Nothing binds directly to these yet —
    /// their access derives entirely from the container above — but they are
    /// real resources with `site:*` / `agent:*` actions in the registry, so
    /// reverse lookups must be able to name them.
    case site
    case agent
    /// A service account is both a resource (it can be read, deleted, and
    /// impersonated — policies apply to it under its project)
    /// and a principal (`IAMPrincipalType.serviceAccount`).
    case serviceAccount = "service_account"
    /// A user record, as the *target* of a `user:*` action. Like
    /// `serviceAccount` this type is both principal and resource, but unlike
    /// every other node it is parentless: a user belongs to organizations
    /// (a set, via `memberOfOrgs`), not to one place in the tree. Nothing
    /// inherits down to it and no binding meaningfully attaches to it — access
    /// comes from the two tier-1 policies, `platform-user-self` and
    /// `platform-system-admin`. It is a node type so that identity-plane
    /// checks go through the one evaluator path rather than a controller-local
    /// `isSystemAdmin` read.
    case user
    /// The deployment itself: the resource of the `platform:*` actions, and of
    /// an action asked about a row that belongs to no organization (STR-410).
    /// A singleton, `IAMNode.platform`, with no table behind it. Parentless
    /// like `user`, and reached the same way: only the tier-1
    /// `platform-system-admin` policy grants anything here. Nothing can be
    /// bound, attached, or scoped to it, so a request that names it as a node
    /// is refused (`IAMNodeType.init(wireName:)`).
    case platform

    /// The node type a request names, or nil when it names none a caller may
    /// use. `platform` is held back: it is where the platform's own checks
    /// land, never a place for a policy or a credential.
    init?(wireName: String) {
        guard let type = IAMNodeType(rawValue: wireName), type != .platform else { return nil }
        self = type
    }

    /// The canonical action that reads this node. Snapshot and DNS record
    /// nodes intentionally share their parent service's action vocabulary.
    var readAction: String {
        switch self {
        case .organization: return "org:read"
        case .organizationalUnit: return "folder:read"
        case .project: return "project:read"
        case .virtualMachine, .vmSnapshot: return "vm:read"
        case .sandbox, .sandboxSnapshot: return "sandbox:read"
        case .image: return "image:read"
        case .network: return "network:read"
        case .floatingIP: return "floatingip:read"
        case .loadBalancer: return "loadbalancer:read"
        case .bucket: return "bucket:read"
        case .securityGroup: return "securitygroup:read"
        case .dnsZone, .dnsRecord: return "dns:read"
        case .volume, .volumeSnapshot: return "volume:read"
        case .site: return "site:read"
        case .agent: return "agent:read"
        case .serviceAccount: return "serviceaccount:read"
        case .user: return "user:read"
        case .platform: return "platform:readHierarchy"
        }
    }

    /// The table whose rows this node type names — the model's own `schema`,
    /// never a guess from the case name (`virtual_machine` → `vms`).
    ///
    /// Every node type but `platform` is backed by exactly one UUID-keyed
    /// table, and the exhaustive switch makes a new node type a compile error
    /// here: anything that reasons about whether a node still exists (the
    /// orphaned-binding sweep, the cascade-coverage guard in
    /// `ResourceBindingCleanup`'s tests) has to be told where to look.
    var table: String? {
        switch self {
        case .organization: return Organization.schema
        case .organizationalUnit: return OrganizationalUnit.schema
        case .project: return Project.schema
        case .virtualMachine: return VM.schema
        case .sandbox: return Sandbox.schema
        case .image: return Image.schema
        case .network: return LogicalNetwork.schema
        case .floatingIP: return FloatingIP.schema
        case .loadBalancer: return LoadBalancer.schema
        case .bucket: return ObjectStorageBucket.schema
        case .securityGroup: return SecurityGroup.schema
        case .dnsZone: return DNSZone.schema
        case .dnsRecord: return DNSRecord.schema
        case .volume: return Volume.schema
        case .volumeSnapshot: return VolumeSnapshot.schema
        case .sandboxSnapshot: return SandboxSnapshot.schema
        case .vmSnapshot: return VMSnapshot.schema
        case .site: return Site.schema
        case .agent: return Agent.schema
        case .serviceAccount: return ServiceAccount.schema
        case .user: return User.schema
        case .platform: return nil
        }
    }
}

/// The global roles. Each role is a curated action group that implies the one
/// below it: `viewer ⊂ operator ⊂ editor ⊂ admin`. Roles are deliberately
/// global (one set across all resource types), not per-service.
enum IAMRole: String, Codable, Sendable, CaseIterable {
    case viewer
    case `operator`
    case editor
    case admin

    /// The next role down in the nesting chain (`admin` implies `editor`, …).
    var implies: IAMRole? {
        switch self {
        case .viewer: return nil
        case .operator: return .viewer
        case .editor: return .operator
        case .admin: return .editor
        }
    }

    /// What `role_bindings.role_id` holds for a policy that gives this role, whole
    /// and alone. The same everywhere.
    var seededID: UUID {
        switch self {
        case .viewer: return UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        case .operator: return UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        case .editor: return UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        case .admin: return UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        }
    }

    init?(seededID: UUID) {
        guard let role = IAMRole.allCases.first(where: { $0.seededID == seededID }) else { return nil }
        self = role
    }
}

/// The curated action-group registry. Membership is a reviewable schema change:
/// a new API action joins a role here by explicit decision, never by default
/// (the deliberate inverse of GCP's auto-absorbing basic roles).
enum IAMRoleRegistry {
    /// Actions granted *directly* by each role, excluding what it inherits via
    /// `implies`. Use `actions(for:)` for the full expanded group.
    static let directActions: [IAMRole: Set<String>] = [
        .viewer: [
            "vm:read",
            "sandbox:read",
            "volume:read",
            "objectstorage:read", "bucket:read",
            "image:read", "image:download",
            "network:read",
            "floatingip:read", "floatingip:list",
            "loadbalancer:read",
            "securitygroup:read",
            "dns:read",
            "serviceaccount:read", "serviceaccount:list",
            // Registry host and username only; the secret is write-only.
            "registrycredential:read",
            "project:read",
            "folder:read",
            "org:read",
            "group:read",
            "quota:read",
            "agent:read",
            "site:read",
            "operation:read",
        ],
        .operator: [
            "vm:start", "vm:stop", "vm:restart", "vm:pause", "vm:resume",
            // Live migration (STR-13). It interrupts the guest less than a
            // restart does. Naming a host also takes `agent:read` on it.
            "vm:migrate",
            "sandbox:start", "sandbox:stop", "sandbox:restart", "sandbox:exec",
        ],
        .editor: [
            "vm:create", "vm:update", "vm:delete", "vm:viewConsole",
            // Full-VM checkpoints (issue #564). Editor, matching
            // `sandbox:snapshot`/`sandbox:restore`: taking one is cheap and
            // non-destructive, but restoring rewinds the machine, so both sit
            // above the operator's start/stop verbs.
            "vm:snapshot", "vm:restore",
            "sandbox:create", "sandbox:update", "sandbox:delete",
            "sandbox:snapshot", "sandbox:restore", "sandbox:export",
            "volume:create", "volume:update", "volume:delete",
            "volume:attach", "volume:detach",
            "volume:snapshot", "volume:clone", "volume:restore", "volume:export",
            // The space of a project on S3 gateways, which its quotas limit.
            "objectstorage:reserve",
            "bucket:create", "bucket:update", "bucket:delete", "bucket:empty",
            // Access keys for clients outside Strato. A key opens a bucket only as
            // far as its maker may read and write the objects there.
            "objectstorage:createKey", "objectstorage:revokeKey",
            "bucket:readObjects", "bucket:writeObjects",
            "image:create", "image:update", "image:delete",
            "network:create", "network:update", "network:delete",
            "floatingip:create", "floatingip:update", "floatingip:release",
            "floatingip:attach", "floatingip:detach",
            "loadbalancer:create", "loadbalancer:update", "loadbalancer:delete",
            "securitygroup:create", "securitygroup:update", "securitygroup:delete",
            "securitygroup:attach", "securitygroup:detach",
            // Zones and records share one service: they are one authoring
            // surface, and a role that can write records but not the zone
            // holding them isn't a distinction anyone has asked for.
            // `attach`/`detach` gate binding a zone to a logical network.
            "dns:create", "dns:update", "dns:delete",
            "dns:attach", "dns:detach",
            "serviceaccount:create", "serviceaccount:update", "serviceaccount:delete",
            "project:update",
        ],
        .admin: [
            // `iam:grantExternal` gates writing a binding whose principal is
            // outside the resource's organization (issue #485). It is a
            // *distinct* action rather than part of `iam:setPolicy` so
            // a policy can give or block it on its own.
            "iam:setPolicy", "iam:readPolicy", "iam:grantExternal",
            "project:transfer", "project:delete",
            "quota:manage",
            "group:manage",
            // An organization's outbound and identity integrations (STR-410).
            // Their reads sit here rather than in viewer: a webhook delivery
            // URL often embeds the receiver's token, delivery history carries
            // payloads from every project, and SCIM tokens and SSF streams
            // describe how accounts are provisioned and revoked. A policy
            // can grant a read on its own.
            "webhook:read", "webhook:manage",
            "ssf:read", "ssf:manage",
            "scim:read", "scim:manage",
            "registrycredential:manage",
            "folder:create", "folder:update", "folder:delete",
            // Members have it without a role. A machine can't be a member, so
            // its role has to say so (#2001).
            "project:create",
            "org:update", "org:delete",
            "agent:manage",
            "site:manage",
            // Lets the whole world read a bucket's objects, so it takes more than
            // changing a bucket otherwise does.
            "bucket:publish",
            labelAction,
            "org:readAuditLog", "org:manageSignIn", "org:manageMembers",
            "agent:readEnrollments", "agent:manageEnrollments",
            "agent:createSite", "agent:createFloatingIPPool",
        ],
    ]

    /// Jobs that used to be part of a wider permission, each with that permission
    /// (#2004). Somebody can now be given such a job alone.
    ///
    /// The wider permission still includes them. So a policy,
    /// policy file or API key that says `org:update` allows or blocks the same
    /// requests as before, whenever it was written: `covers` for data, and
    /// `SwiftCedarEngine` for Cedar text. A block on the job alone takes it out
    /// again.
    ///
    /// A job stays in the service it came from, or `org:*`, `agent:admin` and
    /// the like would change their meaning.
    static let splitActions: [String: String] = [
        "org:readAuditLog": "org:update",
        "org:manageSignIn": "org:update",
        "org:manageMembers": "org:update",
        "agent:readEnrollments": "agent:manage",
        "agent:manageEnrollments": "agent:manage",
        "agent:createSite": "agent:manage",
        "agent:createFloatingIPPool": "agent:manage",
    ]

    /// Whether a list of actions includes `action`, by its own name or by the
    /// permission it was split from.
    static func covers(_ named: some Collection<String>, _ action: String) -> Bool {
        named.contains(action) || splitActions[action].map(named.contains) ?? false
    }

    /// Every action that a list of actions includes.
    static func expanded(_ named: some Collection<String>) -> Set<String> {
        let named = Set(named)
        return named.union(splitActions.keys.filter { covers(named, $0) })
    }

    /// Changes the labels of any resource that has them (STR-465).
    ///
    /// One action for every type, asked in addition to the resource's own
    /// update or create action. Labels are for access decisions, so whoever may
    /// change one may change who gets in. That is why `editor` doesn't carry it.
    static let labelAction = "label:manage"

    /// Actions that bare org membership grants on its own, needing no role
    /// binding (docs/architecture/iam.md: "bare org membership
    /// grants `org:read` and `project:create` — nothing else"). Reverse
    /// lookups must add these, or they under-report every org member.
    static let membershipDerivedActions: Set<String> = ["org:read", "project:create"]

    /// Identity-plane actions on a `User` record. No role carries them, by
    /// design: a caller reaches their *own* record through the tier-1
    /// `platform-user-self` policy, and reaching anyone else's is the
    /// `platform-system-admin` policy's business. They are in the vocabulary
    /// so the schema declares them and the decision log can name them. Note
    /// that a block cannot reach them: it applies at a place and
    /// beneath, and a user record is in none (docs/architecture/iam.md).
    ///
    /// There is deliberately no `user:list` or `user:create`. Listing filters
    /// per row on `user:read` like every other list endpoint, and creating an
    /// invite has no existing record to name as its resource, so it is
    /// `platform:inviteUser` on the platform node.
    static let identityActions: Set<String> = ["user:read", "user:update", "user:delete"]

    /// The read half of `identityActions`.
    ///
    /// A user record is parentless, so it sits in no subtree and a node-scoped
    /// credential could never reach one — which would break `strato whoami` and
    /// the frontend's identity bootstrap for every scoped token. That argument
    /// is entirely about *reading* a record, so only the read half is exempt
    /// from a restriction's node scope (STR-115): a token issued for one
    /// project must not be able to delete users anywhere, which is exactly the
    /// reach the platform node refuses it on every other platform surface.
    static let identityReadActions: Set<String> = identityActions.intersection(readActions)

    /// In-guest command execution on a VM (the guest-agent stack, issue #804):
    /// `vm:exec` is an interactive session, `vm:runCommand` a non-interactive
    /// run with its output captured.
    ///
    /// **No seeded role carries either**, deliberately — not `editor`, not
    /// `admin`. Both are root-on-VM, and a seeded role is inherited down the
    /// whole subtree it is bound on, so a default role carrying them would
    /// confer a shell on every VM beneath every binding written for any other
    /// reason. They are reachable through a policy somebody wrote on
    /// purpose, or through the tier-1
    /// `platform-system-admin` policy, which reaches everything.
    ///
    /// The two are equal in privilege — a one-shot `sh -c` is a shell — and
    /// differ only in what the platform can attest to afterwards, which is why
    /// they are separable at all. docs/architecture/iam.md ("In-guest execution
    /// is never in a default role") carries the full argument for both halves
    /// of the decision; keep it there rather than growing a second copy here.
    static let guestExecutionActions: Set<String> = ["vm:exec", "vm:runCommand"]

    /// File writes and service changes can confer root execution. Grant this
    /// deliberately, never through a seeded editor/admin role (STR-92).
    static let guestConfigurationActions: Set<String> = ["vm:configureGuest"]

    /// Actions no seeded role carries and only the tier-1
    /// `platform-system-admin` policy reaches. `agent:updateArtifact` overrides
    /// the agent's update artifact with an arbitrary URL — that binary is
    /// installed and run as the agent on the hypervisor host, so it is a
    /// strictly larger power than `agent:manage` and gets a name of its own
    /// rather than riding along inside it. A policy can grant it
    /// deliberately; nothing grants it by accident.
    ///
    /// `agent:renewCredentials` issues a credential for the node's identity,
    /// which whoever redeems it can use to read the configuration of every
    /// workload placed there. That can include projects that the holder of
    /// `agent:manage` has no access to.
    ///
    /// `network:announce` puts a project's private subnets into the one routing
    /// table that everything outside a site shares (STR-448). It claims the range
    /// from other projects, so whoever runs the site hands it out: it is also
    /// asked on the site, where a project's own roles and policies don't reach
    /// (#1947).
    static let systemAdminOnlyActions: Set<String> = [
        "agent:updateArtifact", "agent:renewCredentials", "network:announce",
    ]

    /// Reads of the deployment itself, decided on `IAMNode.platform`.
    /// `platform:readDecisions` covers the decision log and the policy-set
    /// version its rows are stamped with.
    static let platformReadActions: Set<String> = [
        "platform:readAuditEvents", "platform:readDecisions", "platform:readHierarchy",
        "platform:readOrganizations", "platform:readWorkloadIdentities",
        // The policies that make people system admins (`SystemAdmins`).
        "platform:readSystemAdmins",
        // Which version runs, whether there is a newer one, and what that would
        // do to the hosts.
        "platform:readRelease",
    ]

    /// Every action on the deployment itself (STR-410). These surfaces used to
    /// skip the evaluator, so they left no decision row and gave a credential
    /// restriction nothing to intersect with.
    ///
    /// Unlike `systemAdminOnlyActions`, no role or policy can list one: it applies
    /// at its place and beneath, and nothing is above the organizations except the
    /// one policy that lists `system-admin` (`SystemAdmins`). Others that name
    /// one are refused, because the action would look granted or
    /// protected and be neither. A credential restriction can name them.
    static let platformActions: Set<String> = platformReadActions.union([
        "platform:inviteUser", "platform:manageWorkloadIdentities", "platform:repairHierarchy",
        // Has every host download the new version and ask it what it would change.
        "platform:checkRelease",
        // A floating IP pool with no owning organization. Pools have no
        // actions of their own: a scoped one is managed through its owner's
        // `org:update` or `folder:update`, which a scopeless one cannot be.
        "platform:manageFloatingIPPools",
        // Which zones outside clients may resolve. They share one namespace
        // across every organization, so no zone's owner can decide it alone.
        "platform:manageInboundDNS",
        // Removing a policy that keeps an organization's
        // own admins from doing it (`requireRuleAdministration`).
        "platform:manageRules",
        // Making someone a system admin, and undoing it.
        "platform:manageSystemAdmins",
    ])

    /// The service of `platformActions`, as a `service:*` pattern names it.
    static let platformService = "platform"

    /// Why a policy that names a platform action is refused.
    static let platformActionReason =
        "Platform actions ('platform:*') belong to system administrators only: no other policy can allow or block one. To make someone a system administrator, use a policy that lists 'system-admin'."

    /// Every action whose name says it reads — the symbolic `read` credential
    /// restriction (STR-115).
    ///
    /// Derived from the names rather than curated, so an action shipped later
    /// lands on the right side by default: a new `:read`/`:list` is readable, a
    /// new verb is not. The others are named explicitly because they read
    /// without saying so in their suffix.
    ///
    /// Three actions a `read` credential can reach on a safe method today are
    /// deliberately *not* here, and lose that reach when their credential's
    /// restriction is enforced against the act instead of the HTTP verb:
    /// `sandbox:exec` (the exec-attach WebSocket is a GET), `vm:viewConsole`
    /// (an editor action the console upgrade also reaches by GET), and
    /// `vm:exec` (the VM exec-attach WebSocket is likewise a GET).
    /// `vm:runCommand` is likewise excluded: a safe HTTP method never turns
    /// guest execution into a read. These are the defect STR-115 exists to
    /// close, not collateral.
    static let readActions: Set<String> =
        allActions.filter { $0.hasSuffix(":read") || $0.hasSuffix(":list") }
        .union(["image:download", "iam:readPolicy", "org:readAuditLog", "agent:readEnrollments"])
        .union(platformReadActions)

    /// The actions the tier-1 `platform-agent-foreign-workloads` forbid
    /// covers. Read by the policy text *and* by the entity-slice loader, which
    /// only pays for the workload-inventory attribute on these actions — one
    /// constant, so the two can never drift into a silently detached ceiling.
    static let agentForeignWorkloadGuardedActions: Set<String> = ["agent:manage", "agent:renewCredentials"]

    /// Every action the registry knows, including the membership-derived ones
    /// that no role carries. This is the action *vocabulary*: policies
    /// validate exact action names against it so a typo can't create a block
    /// that silently protects nothing.
    static let allActions: Set<String> =
        IAMRole.allCases.reduce(
            into: membershipDerivedActions.union(identityActions).union(systemAdminOnlyActions)
                .union(guestExecutionActions).union(guestConfigurationActions).union(platformActions)
        ) {
            $0.formUnion(actions(for: $1))
        }

    /// Actions the vocabulary used to offer although no check ever asked them
    /// (STR-410). Naming one in a block or leaving it out of an allow
    /// looked like protection and did nothing.
    ///
    /// - The `:list` actions: every one of these lists decides `:read` per row,
    ///   which is the stronger question. Asking `:list` as well would refuse a
    ///   list to a credential that may read everything on it.
    /// - `serviceaccount:impersonate`: the flow it was meant to gate does not
    ///   exist. Whoever builds it adds the action back as a reviewed change,
    ///   which is better than waking a grant that old roles already carry.
    ///
    /// They stay declared in the Cedar schema for good. A stored condition may
    /// still name one, and text that names an undeclared action fails
    /// validation: `CedarPolicySetCache` would then drop the *whole* policy.
    static let retiredActions: Set<String> = [
        "vm:list", "sandbox:list", "volume:list", "image:list", "network:list",
        "loadbalancer:list", "securitygroup:list", "dns:list",
        "serviceaccount:impersonate",
    ]

    /// Every action the Cedar schema declares: the live vocabulary, plus the
    /// retired actions stored policy text may still name.
    static let declaredActions: Set<String> = allActions.union(retiredActions)

    /// Why a write that names a retired action is refused.
    static func retiredActionReason(_ action: String) -> String {
        "Action '\(action)' is retired: nothing checks it, so it neither grants nor protects anything. Remove it."
    }

    /// The service prefixes appearing in `allActions` (`vm`, `volume`, `iam`,
    /// …) — the valid left-hand sides of a `service:*` pattern.
    static let actionServices: Set<String> = Set(
        allActions.compactMap { action in
            action.split(separator: ":", maxSplits: 1).first.map(String.init)
        })

    /// The roles whose expanded action group contains `action` — the set a
    /// binding must name to grant it. Empty for an action no role carries
    /// (e.g. `project:create`, which comes from membership instead).
    static func roles(granting action: String) -> Set<IAMRole> {
        Set(IAMRole.allCases.filter { actions(for: $0).contains(action) })
    }

    /// The full expanded action group for a role: its direct actions plus
    /// everything from the roles it implies.
    static func actions(for role: IAMRole) -> Set<String> {
        var result: Set<String> = []
        var current: IAMRole? = role
        while let role = current {
            result.formUnion(directActions[role] ?? [])
            current = role.implies
        }
        return result
    }
}
