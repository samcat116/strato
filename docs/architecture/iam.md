# IAM: Cedar-based Authorization

Every authorization decision in Strato is made by an embedded
[Cedar](https://www.cedarpolicy.com/) evaluator running inside each
control-plane replica, with Postgres as the only authorization store. This page
covers the resource tree, the policy tiers, policies, identity and credentials, and how the evaluator is wired into the request path.

Statements marked **INVARIANT** are load-bearing: the rest of the design
depends on them. Operator configuration is in
[IAM & access configuration](../deployment/iam.md).

## The resource tree

```
Org
 └── Folder  (nests arbitrarily; `OrganizationalUnit` in the database and on the wire)
      └── Project  (leaf container — never contains another Project)
           ├── VM / Sandbox
           ├── Network
           ├── Volume
           ├── Image
           └── Snapshot  (volume, sandbox, or full-VM checkpoint; references
                          its subject by attribute, not as a parent)
```

- **INVARIANT: one parent per resource.** No DAG, no multi-parent inheritance.
  "Who can reach X" is a tree walk and reverse queries stay cheap.
- **INVARIANT: folders nest; projects do not.** A project is the unit of
  resource containment and quota.
- **INVARIANT: the folder tree is acyclic and at most 32 levels deep**
  (`OrganizationalUnit.maxDepth`). Authorization assembles a resource's whole
  ancestor chain before deciding and refuses a chain longer than 64 nodes
  (`IAMResourceTree.maxDepth`). The deepest legal chain is a DNS record:
  record, zone, project, every folder, organization.
- Folder create and move check the depth bound and the ancestry in one
  transaction under a per-organization `folder_tree` advisory lock, so
  concurrent moves cannot commit a cycle.
- `GET /api/hierarchy/validate` reports rows that violate the bound
  (`circular_reference`, `over_depth`); an explicit move fixes them. A folder
  whose own chain loops fails authorization for everyone, so it is repaired
  with the operator command
  `App reparent-folder --folder <id> (--parent <id> | --root)`, which runs the
  same validated move without an authorization decision. Nothing picks a new
  parent automatically.
- **A folder is changed by whoever has the role on it.** Renaming, deleting and
  adding folders inside each take the `folder:*` action on that folder (the
  organization, for the top level) and nothing above it. A move takes
  `folder:update` on the folder and on every place it leaves, and
  `folder:create` where it goes. The places it leaves are its parent and each
  one further up that isn't above the new place too. The folder stops inheriting
  from them, so nobody can move it out from under a guardrail set where they
  have no say.
- **Org, folder, and project are themselves resources.** Permissions to
  manipulate them (`project:create`, `iam:setPolicy`, `project:transfer`) flow
  through the same evaluator as `vm:start`.
- Legal parentage is enforced at write time (`Project.validate()`,
  `ResourceQuota.validate()`). A violation is `400`, not `403`: structural
  illegality is a type error, not an authorization outcome.
- **`environment` is an attribute on resources, not a container.** It has no
  inheritance of its own.
- Agents and sites are org- or folder-scoped resources.
- **Node ids are never reused** (UUIDv4). An orphaned binding on a recycled id
  would silently start granting again.

**Evaluation rule — never add a clause:**

```
explicit forbid  >  explicit permit  >  default deny
```

## The tiers

Every rule belongs to exactly one tier. The tier determines which store it
lives in and who may write it. All tiers use one language and one evaluator.

| Tier | What | Authored by | Enforced |
|---|---|---|---|
| **0 — Structure** | Legal parentage, resource types | Strato (schema) | Write time → `400` |
| **1 — Platform policy** | Built-in policies such as `platform-system-admin` | Strato | Evaluation; immutable to customers |
| **2 — Blocks** | Policies that block, and guardrails from before them | Org, folder, and project admins | Evaluation; explained at write time |
| **3 — Grants** | Policies that allow, and the rules from before them | Customers | Evaluation |

[Policies](#policies) are the one way to allow or block something. The other rules
described here, [guardrails](#guardrails-tier-2), [custom roles](#roles-are-rows) and
[authored policies](#authored-policies), are from before them. They still decide,
and can be changed and deleted, but not added. See
[turning them into policies](#turning-older-rules-into-policies).

## Guardrails (tier 2)

- **INVARIANT: guardrails are `forbid`-only.** A guardrail can never grant.
  This is enforced three ways: `GuardrailEffect` has one case, the store
  rejects a `permit`-shaped request with `400`, and the table carries
  `CHECK (effect = 'forbid')`.
- **The default ceiling is fully permissive.** Ceilings only subtract.
- Guardrails attach to tree nodes and inherit downward. All ceilings in the
  ancestor chain apply — they **intersect**; never "nearest wins".
- Principal-side and resource-side ceilings are the same mechanism: which side
  of the `forbid` is constrained.
- Guardrails cannot ceiling `user:*` or `platform:*` actions; see
  [The identity plane](#the-identity-plane-is-a-resource-type) and
  [The deployment](#the-deployment-is-a-resource-type).

### The guardrail store

Guardrails live in `iam_guardrails` (`GuardrailStore`,
`POST/GET/PATCH/DELETE /api/iam/guardrails`). A write sends **either** matchers
from the fixed vocabulary below **or** a hand-written Cedar `forbid`
(`cedarText`). Sending both is a `400`.

| Field | Vocabulary |
|---|---|
| attach node | `organization`, `organizational_unit`, `project` — containers only |
| actions | exact registry actions, `service:*`, or `*` (empty ⇒ `*`) |
| principal match | `any`, `user`, `group`, `external_to_organization` |
| resource match | `any`, `environment` |

- **`cedar_text` is the compiled source of truth.** The policy-set cache
  compiles it verbatim under `guardrail-<id>`, so what is stored, shown, and
  enforced is one string. Guardrail DTOs return it. An `authored` flag records
  which input produced the row; on an authored row the matcher columns are
  inert. A row with a null `cedar_text` is compiled from its matchers.
- **A hand-authored forbid is held to the guardrail shape** (`GuardrailText`):
  forbid-only, resource scope contained inside the attach node, and not
  self-locking. It is compiled against the live schema at write time, so Cedar
  errors are a `400`.
- **Wildcards cover actions that ship later.** A `vm:*` ceiling keeps holding
  when a new `vm:` action is added. Exact action names are validated against
  the role registry, so a typo cannot produce a ceiling that protects nothing.
- **`external_to_organization` makes cross-org access ceilable.** It compiles
  against the attach node's resolved organization.
- **An unconditional ceiling over `iam:setPolicy` is refused**, because it
  would outlaw its own removal. The rule keys on whether the action patterns
  *match* `iam:setPolicy`, so `*`, `iam:*`, and a bare `iam:setPolicy` are all
  refused. Conditioned ceilings over it ("contractors may not set policy
  here") stay legal. For an authored guardrail the check is structural and
  conservative: it fires on an unconstrained principal, no conditions, and an
  action scope that could reach `iam:setPolicy`.
- **A rule is always removable from above.** A conditioned forbid can exempt
  only its author and so shut everyone else out of the node, admins of the
  organization and system admins included. Reading, changing and deleting an
  existing guardrail or authored policy is therefore asked at its node first,
  then at each container above it, and last as `platform:manageRules` on the
  platform. A rule reaches no higher than its own node, so it cannot close that
  way (`Request.requireRuleAdministration`). For ancestor recovery, the
  credential must cover the requested rule action on the rule's actual node;
  only the principal's authority is checked at the ancestor. The separate
  platform recovery action still requires `platform:manageRules` on the platform.
  The admin removes the rule first
  and then does whatever it forbade. If the rule also hides the project from
  them, they need the API for this: `GET /api/iam/guardrails` and
  `GET /api/iam/policies` with the project's ID.
- **Guardrails can be disabled without being deleted.** The row remains the
  record of what was in force.
- `GuardrailStore.forbidding` returns *every* ceiling in the way, not the
  first, so removing one never appears to unblock a request the next one still
  blocks.

### The write-time ceiling report

Enforcement happens at evaluation time. On a binding or guardrail write, a
symbolic analysis additionally reports which guardrails narrow the grant. It
**reports; it never refuses the write**. The analysis never runs on the
request path of ordinary requests.

A binding write returns the ceilings that narrow it:

```
201 Created
{ "ceilings": [{
    "guardrail":        "organization/Acme/no-prod-for-contractors",
    "setBy":            "alice@acme (organization admin)",
    "explanation":      "grants editor on project resources tagged \"prod\"
                         to principals in group \"contractors\"",
    "ceilingedActions": ["vm:create", "vm:delete", "vm:update"]
}] }
```

An action is listed in `ceilingedActions` only if the ceiling's action scope
covers it **and** it can reach a resource type the ceiling matches. A guardrail
write returns the bindings it now shadows (`shadowedBindings`). Each write is
logged with what it changed.

How the question is answered (`GuardrailWriteReport`):

- **The principal side is resolved from the database.** Group and org
  membership are facts; a solver told nothing about them would assume every
  principal might be in every group. A group binding is checked against the
  group *and* everyone in it, machines included.
- **The action side is resolved from the registry**, which is finite.
- **The resource side is decided by the solver**: can a resource exist beneath
  *both* the binding's node and the ceiling's attach node, carrying the
  attributes the ceiling matches on? The proposed binding is written as the
  `permit` it amounts to, the guardrail is re-emitted as a `permit` (the
  solver-facing projection of `GuardrailRendering`), and the solver decides
  whether both can allow one request. This runs once per reachable resource
  type per candidate guardrail.

Limits:

- **Matcher guardrails only.** An authored guardrail's principal side is
  free-form Cedar the analysis cannot resolve against the database, so
  authored ceilings give no write-time explanation. They are enforced exactly
  at evaluation time, and the denial names them.
- **Best effort, never silent.** `IAM_SYMCC_SOLVER_PATH` (or `cvc5` on `PATH`)
  names the SMT solver; the control-plane image ships one. With no solver, a
  failing one, or a slow one, the write is accepted and the response sets
  `analysisUnavailable`, so an empty `ceilings` list is not mistaken for an
  all-clear. Readiness does not depend on the solver.
- **Bounded.** `GuardrailWriteReport.analysisBudget` (15 s) caps the whole
  report. It is checked between solver invocations, so the worst case is the
  budget plus one analyzer timeout. Exceeding it is reported as
  `analysisUnavailable`.
- **Two call sites skip the analysis**: the admin grant for whoever creates a
  project or an organization (the create was already authorized, guardrails
  included), and provisioning
  (OIDC claim sync, SCIM, invite redemption, bootstrap), which has no response
  body to carry an explanation.

## Grants (tier 3)

### Policies

A policy (`policies`) says what is allowed or blocked, for whom, where, and
until when. It is the one way to give access: `/api/policies`
(`AccessPolicyController`), the Policies page, `strato policy` and policy files
all write the same objects. The [authored policies](#authored-policies) under
`/api/iam/policies` are a different thing.

- **Permissions** (`PolicyPermission`) are actions, or the sets `viewer`,
  `operator`, `editor` and `admin`, or the part of a set for one service
  (`vm:editor`). Sets are kept as written and read with each request, so they
  include the actions that later releases add to them. Only a block may use
  `vm:*` and `*`.
- **Who and where** are rows. An allow has one `role_bindings` row for each
  pair of principal and place. A block has one `policy_entries` row for each
  principal it names (`who`), leaves out (`except`), and each place (`where`),
  or `everyone` set.
- **[Labels](#labels-in-policies)** can stand in for names among who and except, and
  narrow a place to what has them.
- **A block wins** over every allow, including those of system administrators,
  and reaches everything below its places.
- **`condition`** is a Cedar expression that must hold too.
- **`ends_at`** is checked with each request, like `expires_at`, which repeats it
  on the bindings.
- **`origin`** says what made it: a person (`manual`), a sign-in provider's role
  mapping (`sign_in`), an `invitation`, or `files`.
- A trigger deletes a policy when its last pair, its last place, or the last
  name of a block goes. A block for named people never turns into one for
  everyone.

**What else writes policies.** Each makes ordinary ones, with its own `origin`:

- **Sign-in** (`SignInPolicies`) gives the role that a provider's mapping finds in
  the token. `origin_ref` is the provider. It changes and removes only policies
  that sign-in made, so access that a person gave stays. While the provider is on
  and maps roles, people can't change those policies, because the next sign-in
  would undo it. After that they can, and the policy becomes theirs (`manual`).
- **Accepting an invitation** gives the `access` that the invitation names.
- **Creating a project or an organization** makes its creator an administrator.
- **Bootstrap** makes the first user an administrator of the first organization
  and project.

**Deprecated endpoints** give or list roles: members and groups of a project,
members and groups of a folder, `resource-bindings`, `workload-grants`, a service
account's `project-role`, a VM's `project-grant`, `PATCH` on an organization's
members, and `role` in an invitation. They work for one more release, and answer
with a `Deprecation` header and a `Link` to `/api/policies`
(`DeprecatedEndpointMiddleware`). They change a policy only when it is exactly one
role for one principal in one place. For any other they answer `409` and name it.

**Servers from before policies** can run next to newer ones. They read the
bindings. A policy that is one whole role is that role to them. Any other row
carries `RoleBinding.noRoleID` and a `condition`, and they skip it: they allow
less, never more. `PolicyLinker` gives a policy to each binding that such a
server wrote, at startup and in the maintenance loop. For a block,
`PolicyBlockMirror` writes a guardrail for each of its places, with the block's
Cedar text and `iam_guardrails.policy_id`. Newer servers skip those rows, also in
the guardrail endpoints. Guardrails have no end date, so an older server goes on
blocking after the policy has ended.

**Reading** a policy takes `iam:readPolicy` at one of its places, or above it. The
other places are only counted (`hiddenPlaces`). A policy that the caller can't
read is not found.

**Saving** goes through `AccessPolicyWriter`, which refuses a policy unless:

1. The author holds `iam:setPolicy` at every place it gets. Changing or deleting
   one takes that at every place it has, or at a place above.
2. Everyone it names is in the organization, or the author holds
   `iam:grantExternal` at the places. Taking an outsider's access away doesn't
   need it. An ID that nobody has gets the same refusal as an outsider.
3. A system administrator adds it, if it allows one of the
   `systemAdminOnlyActions`.
4. The organization keeps an administrator (below).
5. A block leaves its author a way to change it: the author isn't one of those it
   blocks, or holds `iam:setPolicy` above it, or is a system administrator. A
   condition doesn't count as a way out.
6. Its `revision` is still the one the author saw.

All places of a policy are in one organization. An allow can't become a block.
Policies from sign-in or files are changed only there.

**Files.** `POST /api/policies/plan` and `/apply` take a whole set of policy files
(`PolicyFileSet`). A set has a name, and each of its policies keeps it
(`origin = files`, `origin_ref`). An apply adds, changes and removes only policies
of its own set, all in one transaction. A file that says exactly the same as a
policy made by hand takes that one over. Any other policy of the same name is a
conflict. If none of the set's policies is in the files, they are refused, because
that is what two repositories with one name look like. The caller must control
every place that the set reaches.

A plan has a `fingerprint` of the files and of each policy's `revision`. An apply
needs it, and refuses when it would do something else than that plan. `access` in
the plan is taken over the whole set, so moving a permission from one file to
another shows nothing there. It doesn't look at policies outside the set.
`GET /api/policies/export` gives the policies in the form that a plan takes, with
the reason for each one that files can't say. `POST /api/policies/:id/detach` stops
managing one from files.

`POST /api/policies/lookup` turns names such as `vm/billing/web-1` into IDs, for
the command line and for files. It finds only what the caller may read, and
answers for anything else as if it didn't exist. A name that fits several things
is refused with the ID of each.

`POST /api/policies/preview` runs the same checks and saves nothing. It reports
which blocks take from an allow, or which allows a block takes from
(`AccessPolicyReport`). It compares names, places and permissions. It doesn't
evaluate conditions, and leaves out authored policies.

A write that touches a condition or a block goes through
`PolicySetVersionService`, since servers compile those. Until a server has
compiled a new or changed condition, an allow gives nothing there, and a block
applies to all it names.

A save holds the policy's row and then the rows with its names. If a deletion is
taking a name out at that moment, the save is refused and not kept waiting, since
the deletion takes those rows in the other order.

A server from before policies revokes a single row of `role_bindings`. A policy
with several people and places can then lack one pair. It can only be deleted,
because saving its names would give the revoked access back.

**The last administrator** of an organization can't be removed or demoted.
`OrganizationAdmins` decides who counts: people named directly in a policy or
binding that contains `admin`, without a condition or an end date, whose account
can sign in.

### Labels in policies

`PolicyLabels.swift` holds the forms that a policy can match a label in:

- **`{"type": "label", "key": "team", "value": "payments"}` in `who` or `except`** is
  every person and machine in a group of the policy's organization that has the
  label. Without `value`, any value will do. Lines of a list are alternatives, so
  names and labels can be mixed. A machine's own labels don't count: whoever may
  label a VM could otherwise give it access.
- **`labels` on a place** narrows it to the resources below it that have all of
  them. The same place can be listed again with other labels, as an alternative.
- **`sameLabels` on a place** narrows it to what has the caller's own value for
  each of these keys. One policy then does for every team.

A label is looked up on the resource itself, since labels aren't inherited. In
an allow, a missing label is no match. A block that is narrowed must say in
`unlabeled` whether it blocks what lacks the label (`block`) or lets it be
(`allow`). For `sameLabels`, that also covers a resource whose label the caller has
no value for at all.

**An allow with labels never allows creating**, or listing and filling a container,
because such a question is about the container and not about what will be in it.
For a new DNS record, the container is its zone.
Saving one with only such permissions is refused. A block that is narrowed does look
at them: it compares with the labels that the request asks for.

A row holds a principal of type `label`, whose ID is made from the organization, the
key and the value (`LabelTerm.principal(in:)`), so a request finds it with the same
index as a group. The text, the narrowing of the places and `unlabeled` are in
`policies.labels`, as JSON.

An older server gives nothing for such an allow. For a block, its guardrail covers
all of the place, all callers where the policy names some by label, and no
exceptions by label: more than the block says, until the update is done.

### Turning older rules into policies

`App convert-rules` (`RuleConversion`) turns custom roles, guardrails and authored
policies into policies. Without `--apply` it is a trial of the same work: everything
runs in one transaction, which is rolled back.

- **A guardrail** becomes a block with the same actions, place and callers. Its
  matchers and what a hand-written text says beyond its scope become the
  `condition`.
- **An authored policy** becomes an allow or a block in the same way. Its place is
  its owner, and not a smaller one that its text names, which goes into the
  `condition`: whoever manages a policy's places can change it, and converting must
  not give the admins of a project control over what the organization set.
- **A custom role** is copied into every policy that uses it, as `permissions` and,
  if its text has a condition, as part of the `condition`. Then the role goes.
- **A rule that no policy can express stays**, with a reason that says what to do:
  one that allows everyone or every permission, one that is switched off, a role
  that a sign-in provider or an open invitation gives.
- **A rule that decides nothing is removed**, such as a role that nobody has.

**INVARIANT: converting changes no decision.** `RuleConversionCheck` asks the
evaluator the same questions before and after, inside the transaction: the callers
and places that the rules name, some that they don't, and each action, up to a limit
for each rule. One different answer rolls everything back.

`POST` to `/api/iam/roles`, `/api/iam/guardrails` and `/api/iam/policies` answers
`410` (`Application.requireAcceptsOlderRules`). The stores, the endpoints and this
command go in a later release, which refuses to start on a database that still has
such rules.

### Role bindings

`role_bindings` holds the pairs of the policies that allow:

```
(principal_type, principal_id, role_id, node_type, node_id,
 policy_id, condition, expires_at, created_by, created_at)
```

`policy_id` decides what a row gives. A row without one gives its role. That is
a row from an older server that isn't linked yet, or one on a node that belongs
to no organization.

- **Principals** are users, groups, service accounts, and registered
  workloads. People and machines can be in groups. A machine is never a member
  of an organization, so every grant it has is a listable binding of its own or
  of a group. See [Groups](#groups).
- **Nodes** are any tree node: org, folder, project, or an individual
  resource.
- Bindings are many-to-many. The one-parent rule constrains resources, never
  principals.
- **Role identity is always a UUID.** `role_id` names an `iam_roles` row and
  request DTOs accept UUIDs only. Role names are display data.
- `user_organizations` records bare organization membership, which is an
  identity fact and never an authorization input. The deprecated `role` in the
  member list comes from the policies (`OrganizationRoles`). The `role_id` column
  is unused, and stays for one release because older servers read it.
- **Membership.** Inviting someone takes `org:manageMembers`, and `iam:setPolicy`
  too when the invitation gives access. Removing a member takes both, because their name
  goes from every policy in the organization. An OIDC provider that hands out
  roles or groups takes `org:manageSignIn` and `iam:setPolicy`, for every change
  to it.
- **`expires_at` is enforced at read time** by
  `QueryBuilder<RoleBinding>.active()`, on every path that decides from
  bindings. Write and sweep paths do not filter: `grant` must find an expired
  row to refresh it, and revoke must still delete it.
- **Bindings are read per request**, so grant and revoke need no cache
  invalidation and take effect on the next request on every replica.
- **Bindings are written and removed in the same transaction as the resource
  they protect.** The table has no foreign key to its node, so each delete
  path revokes its own node's bindings with
  `RoleBindingService.revokeAll(nodeType:nodeID:)`, or
  `ResourceBindingCleanup` for nodes that cascade:
  - VMs and sandboxes take their snapshots.
  - A project takes its images, networks, security groups, floating IPs, DNS
    zones and records, volumes and snapshots, buckets, and service accounts.
  - A folder or organization takes the projects under it.
  - Cascading *principals* are handled the same way: a project takes its
    service accounts, an organization its groups and directly registered
    workloads.

  `ResourceBindingCleanup` declares both parent→child sets, and its tests hold
  them against the real `ON DELETE CASCADE` foreign keys, so a new cascading
  child fails the build instead of leaking bindings.

`condition` on a binding only makes older servers skip the row. The schema
refuses one without a policy, and the entity slice skips and counts any it finds.

### Roles are global action groups

Every API operation is a named Cedar action (`vm:start`, `volume:attach`,
`project:transfer`, `iam:setPolicy`, …). A role is a named, curated action
group. The seeded roles nest:

```
viewer   ⊂  operator  ⊂  editor  ⊂  admin
```

| Role | Contains (illustrative) |
|---|---|
| `viewer` | `*:read` except the integration reads below, `floatingip:list`, `serviceaccount:list`, `image:download` |
| `operator` | viewer + `vm:start/stop/restart/pause/resume/migrate`, `sandbox:start/stop/restart/exec` |
| `editor` | operator + `*:create/update/delete`, `volume:attach/detach/snapshot/clone/restore/export`, `vm:viewConsole`, `vm:snapshot/restore` |
| `admin` | editor + `iam:setPolicy`, `iam:readPolicy`, `iam:grantExternal`, `project:transfer`, `quota:manage`, `group:manage`, `folder:create`, `label:manage`, `org:update`, `agent:manage` and the jobs split from them, `site:manage`, `webhook:*`, `ssf:*`, `scim:*`, `registrycredential:manage` |

`IAMRoleRegistry` is the source of truth. Roles are global (one set across all
resource types), and a new action joins a role by explicit decision, never by
default. Ceilings are the opposite: subtractive and automatically covering.
`CedarSchemaTests.seededRoleChainNested` checks the nesting, and
`SwiftCedarEngineTests.roleActionEnumeration` evaluates the assembled role
policies.

**Organization integrations have their own actions.** Webhooks, SSF streams,
and SCIM tokens are not IAM nodes, so each decides `<service>:read` or
`<service>:manage` on the organization. Their reads are in `admin`, not
`viewer`: a webhook URL often embeds the receiver's token, delivery history
carries payloads from every project, and SSF and SCIM describe how accounts are
provisioned and revoked. Registry pull secrets decide `registrycredential:read`
(`viewer`; only host and username are returned) and
`registrycredential:manage` (`admin`) on the project. None of these is implied
by `org:read`, `org:update`, or `iam:setPolicy`.

**Jobs split from a wider permission.** `org:update` and `agent:manage` used to
cover jobs that now have a permission of their own, so that somebody can be given
one of them alone:

| Wider permission | Jobs |
|---|---|
| `org:update` | `org:readAuditLog`, `org:manageSignIn`, `org:manageMembers` |
| `agent:manage` | `agent:readEnrollments`, `agent:manageEnrollments`, `agent:createSite`, `agent:createFloatingIPPool` |

The wider permission still includes its jobs, in everything that names one:
policies, policy files, custom roles, guardrails, API keys and Cedar text. So
nothing written before the split changes its meaning, and no stored row had to
be migrated. To allow `org:update` without one of its jobs, add a policy that
blocks the job.

- `IAMRoleRegistry.splitActions` holds the pairs, and `IAMRoleRegistry.covers`
  answers for lists of permissions.
- Cedar text is asked under the name it knows. `SwiftCedarEngine` puts the job to
  the policies whose text names it, and the wider permission to all others, and
  then combines the answers: one that forbids wins. That holds for any text, also
  for `unless { action == Action::"org:update" }`.
- A job stays in the service it came from, and applies to the same resource
  types. Otherwise `org:*`, `site:*` or `agent:admin` would change what they
  cover. That is why creating a site is `agent:createSite`.
- The mirror of a block for older servers names the wider permission, since those
  drop a text with an action they don't know. They therefore block more than asked
  until they are updated.

**Quotas.** Changing a quota takes `quota:manage` (`admin`) on what it limits: an
organization, a folder or a project. A folder's quota takes it on the
organization as well, so an admin of the folder alone cannot raise the limit the
organization set.

**Labels and annotations.** Organizations, folders, projects, VMs, sandboxes,
images, volumes, all snapshots, buckets, networks, floating IPs, load balancers, security
groups, DNS zones and records, service accounts, sites, agents, and
[groups](#groups) each carry
both, as string maps with at most 64 entries. Neither is inherited. An agent
enrolls without any, and gets them through `PATCH /api/agents/:id`.

- *Labels* are meant for access decisions, so changing them takes
  `label:manage` (`admin`) on the resource, on top of its own update action.
  Setting labels on a new resource takes it on the container it is created in.
  The caller's own labels are [an exception](#your-own-labels-on-something-new).
  A request that changes labels without it is refused as a whole. Rules can
  [read them](#labels-in-rules), and a key that a rule depends on can be locked.
- *Annotations* are free-form, and the resource's update action is enough to
  change them. **No policy may read an annotation**: anyone who can edit the
  resource can write one. A guest reads its VM's annotations as instance tags,
  and never sees labels. What used to be a site's `labels` are its annotations.

Lists can be [filtered by either](../api-reference.md#finding-resources-by-label).
A filter narrows a list before each row is authorized, so it gives no access.

Neither is part of what an agent realizes, so changing them advances no
generation and starts no operation.

A copy starts with the labels and annotations of what it was made from, and that
takes no permission. Without this, copying data would be a way around the access
decided for it. It covers a snapshot of a VM, sandbox, or volume, a volume clone,
a volume made from a snapshot, and a sandbox forked from one. Labels sent with
the copy request replace the source's, and take `label:manage` on the project if
they differ. Restoring a snapshot in place leaves the resource's labels alone. A
volume or VM made from an image doesn't take the image's.

Every label that is added, changed, or removed is kept in `label_changes`, with
the old and new value, the time, and the caller. The labels a resource had at a
past time are its changes up to then, applied in order. Database triggers write
the rows as the transaction that stores the labels commits, so no path can skip
them, and their time is when others could first see the change. The
database can't see the caller, so a transaction names it first:
`save(labelsBy:on:)`, or `LabelChange.attribute(to:on:)` where something else
does the saving. A change without a name is recorded as `system`. Rows can't be
updated or deleted, and outlive the resource. See
[audit logging](../deployment/audit-logging.md#label-history) for reading them.

`Request.authorizedLabelChange`, `authorizedInitialLabels`, and
`authorizedCopyLabels` (`ResourceLabels.swift`) make these checks for every type.

### Your own labels on something new

Creating a resource gives no access to it, and only admins may change labels. So
that somebody can still create what their team's policy covers, they may give a new
resource a label that they carry with the same key and value (`OwnLabels.swift`),
without `label:manage`:

- Only labels from groups of the resource's organization count. Machines carry
  the labels of their groups too.
- It also works where the key is locked, since an admin gave them that value.
- It doesn't allow changing or removing the label later, and doesn't apply to
  copies, which keep the labels of their source.
- It doesn't apply to groups. Members carry the labels of a group, so whoever may
  create groups would hand on their own access.
- A block of `label:manage` still refuses it, and so does a block of the create
  action that matches the label.

`GET /api/projects/:projectID/own-labels` lists them, without those that a block of
`label:manage` refuses. For a DNS record, `dns_zone_id` names its zone, so that
policies on the zone count too. `usedInPolicies` marks the
keys that a policy that allows something in the project matches with one of the
caller's values, and `prefill` those that the create forms fill in. They ask
instead when there are several values, when a resource can't have that many labels,
or when a block refuses the labels together or something couldn't be created because
of them.

### Labels in rules

Authored guardrails and policies, custom roles, and the condition of a policy can
read the labels of the resource that a request is about. Cedar gets them as
entity tags:

```
forbid(principal, action == Action::"vm:delete", resource in Organization::"…")
when { resource.hasTag("class") && resource.getTag("class").contains("production") };
```

- **A tag is a set of strings**, today always with one, so rules use `contains`.
- **Only the resource itself has tags.** Labels aren't inherited, so the project
  or folder it is in comes without them, and a rule can't mistake one for the
  other. A rule about creating something reads the labels of the place it is
  created in, because that is the resource then.
- **Annotations are never passed on.**
- **A rule must say what happens without the label.** Cedar refuses a text that
  reads `getTag` without testing `hasTag` first. For a `forbid`, decide whether
  resources without the label are blocked:
  `!resource.hasTag("class") || …` blocks them.
  `GET /api/iam/label-coverage?nodeType=&nodeId=&key=` counts them.
- **A rule for all actions needs a type.** Users and the deployment have no tags,
  so such a rule starts with `resource is VM &&`, or names its actions.

**Labels that a request asks for** are in `context.newLabels`, for the create
action and for `label:manage`. This is how a rule can demand a label on anything
new, or refuse a value:

```
forbid(principal, action == Action::"vm:create", resource in Folder::"…")
when { context has newLabels && !context.newLabels.hasTag("team") };
```

The create action is checked twice: first in general, where `newLabels` is
absent, and then with the labels. So start with `context has newLabels`, and don't
let a `permit` depend on it: the first check would refuse everyone.

**Locked labels.** Whoever may change a label can change which rules apply to a
resource. A label key can therefore be locked at an organization or a folder
(`label_key_locks`, `/api/organizations/:organizationID/label-locks`). On
anything below, setting that label, changing it, or removing it also takes
`label:manage` where it is locked. The refusal names the lock.

- It holds for new resources, updates, and copies. A copy keeps a locked label,
  except into another project where the key is locked: bringing it along or
  leaving it out both take the permission at that lock.
- Moving a project or folder in takes the same permission if something in it has
  the label. A move and a label change at the same moment wait for each other, and
  the later one is refused with `409` if the lock now matters.
- Locking and unlocking take `label:manage` at that place. A lock takes nothing
  from whoever has that, and a lock further down never opens one above.
- Labels that are set already stay as they are.
- An update replaces all labels, and is decided on the labels the resource had
  when the request began. If somebody else changes them before it is saved, it is
  refused with `409`, so it can't undo a change to a locked label.
- **Changing an authored guardrail locks the keys that its text newly reads**, at
  the guardrail's node. `lockLabelKeys` replaces that choice; an empty list locks
  none. Keys can't be locked at a project, so for a guardrail there, whoever has
  `label:manage` on the project can change whether it applies. The same goes for
  authored policies, which lock nothing by themselves.
- **Saving a policy that blocks locks the keys that its condition newly reads, and
  those that newly narrow the place**, at each organization and folder it applies to,
  and at a place it gets later. The labels in `who` aren't locked: people carry the
  labels of their groups, which belong to the whole organization.
  `lockLabelKeys` works as for a guardrail, and a preview says which keys would be
  locked. The form asks. Policy files have no such choice: a plan lists the keys as
  `locked labels`. An allow locks nothing unless asked, because an admin below who relabels
  something to let it in could allow the same there. The exception is an allow
  with one of the `systemAdminOnlyActions`, which locks like a block.
- Deleting a rule leaves its locks.

`GET /api/{organizations,projects}/{id}/label-keys` says for each key where it is
locked and whether a rule reads it. `LabelKeyLocks` and `LabelRules` hold the code.

**Volume actions.** `volume:export` is separate from `volume:snapshot` because
an export copies data out of the storage pool. Making a volume from an export
needs `volume:clone` on the source volume.

**Restoring in place.** A restore replaces the state of a VM, sandbox, or volume,
so the permission is asked there: `vm:restore`, `sandbox:restore`, or
`volume:restore`. For a VM or sandbox it is also asked on the snapshot, which
belongs to the project and which a policy can protect separately. So a role on
only the snapshot or only the machine is not enough. A role on the project
covers both.

**Actions in no seeded role:**

| Action | How it is reached |
|---|---|
| `user:read`, `user:update`, `user:delete` | Tier-1 policies ([identity plane](#the-identity-plane-is-a-resource-type)) |
| `platform:*` | `platform-system-admin` only ([the deployment](#the-deployment-is-a-resource-type)) |
| `agent:updateArtifact`, `agent:renewCredentials`, `network:announce` | `platform-system-admin`, or a custom role ([agent restrictions](#agent-and-network-restrictions-as-policy)) |
| `vm:exec`, `vm:runCommand` | A custom role, or `platform-system-admin` ([in-guest execution](#in-guest-execution-is-never-in-a-default-role)) |
| `vm:configureGuest` | A custom role, or `platform-system-admin` ([guest configuration](#guest-configuration)) |

**Retired actions.** Nine actions that nothing checks are retired: `vm:list`,
`sandbox:list`, `volume:list`, `image:list`, `network:list`,
`loadbalancer:list`, `securitygroup:list`, `dns:list`, and
`serviceaccount:impersonate`. List endpoints decide `:read` on every row
instead.

- They are absent from the seeded roles, the action catalog, and `can-i`.
- A new guardrail naming one is refused with the reason.
- A role or credential written with one alongside live actions sheds it.
  Hand-written role text may keep the name; it grants nothing and is left out
  of the role's action list.
- They stay declared in the Cedar schema (`IAMRoleRegistry.retiredActions`)
  and **must not be deleted from it**: a stored row naming an undeclared
  action fails validation and the policy-set cache drops the whole row — for a
  guardrail, every ceiling in it.

### In-guest execution is never in a default role

Running a command inside a VM's guest is two actions: `vm:exec` (interactive
session) and `vm:runCommand` (non-interactive, output captured). **No seeded
role carries either.** Both are root-on-VM, and a seeded role bound at an org
would confer a shell on every VM beneath it, including projects created later.
An org admin holds `iam:setPolicy` and can allow them in a policy or author a role
that grants them; the binding row is then a listable answer to "who has a shell on this fleet".

The split is about **attribution, not privilege**. A one-shot `sh -c` is a
shell. A non-interactive run carries its exact argv and captured output in a
durable record; an interactive session is a byte stream the control plane
never parses. Two actions let an organization allow recorded commands while
refusing unrecorded shells. Both are in the `vm` service group, so a `vm:*`
ceiling covers them.

Sandboxes have a single `sandbox:exec` (in `operator`): a sandbox is ephemeral
compute that exists to be executed in. `sandbox:exec` also covers connecting to
a port inside the sandbox, and seeing the values of its environment variables,
which often hold secrets. With `sandbox:read` alone a response has the names,
empty values, and `envValuesHidden: true`.

**Interactive routes are GETs.** The console, the display and the exec attach
are WebSocket upgrades, so their method says nothing about what they allow. Each
handler asks for `vm:viewConsole`, `vm:exec` or `sandbox:exec` before it
upgrades (`Request.upgradeToWebSocket`), and a refusal is an ordinary `403`.

### Guest configuration

`vm:configureGuest` permits replacing root-level guest intent and reading its
raw file contents through `/api/vms/:vmID/guest-config`. No seeded role carries
it; a custom role must grant it on the VM or its hierarchy. `vm:*` guardrails
cover it. A read-only credential cannot use it, including on the GET route.
Updating also requires `vm:read` because the response contains the VM. Ordinary
VM details contain no raw guest file contents. An idempotent replay rechecks
the grant before returning a cached outcome.

### Roles are rows

Roles are rows in `iam_roles`. The four seeded roles have fixed well-known ids
and are reconciled from the code registry at boot (`RoleRegistrySync`). Custom
roles are ordinary rows beside them, so they compile, bind, and appear in
`who-can` the same way.

- **`cedar_text` is the source of truth** for what a role grants. It is
  compiled into the policy set verbatim under `role-<row uuid>`. The `actions`
  column is derived from that text on every write by reading the action scope
  from Cedar's EST (`CedarPolicyInspector`).
- **Ownership scopes a role.** `owner_type` is `platform` (the seeded
  defaults), `organization`, or `project`. A role is bindable on its owner and
  everything beneath it (`IAMRoleOwnerType.ownerIDs(along:)`). Deleting an org
  or project removes the roles it owns.
- **The role API** (`/api/iam/roles`) is gated on the owner with
  `iam:readPolicy` / `iam:setPolicy`. A write takes **either** an action list
  (the server generates the permit) **or** hand-written `cedarText`, for cases
  an action list cannot express such as `resource.environment == "staging"` or
  an MFA condition.
- **Advanced text is held to the role shape:**
  - permit-only — a `forbid` here would be a ceiling invisible to the
    guardrail API;
  - unconstrained principal scope — bindings decide who holds a role;
  - enumerable action scope (`action in [...]`, all from the registry);
  - gated on this role's own grants fields and no other role's.
- The candidate is compiled against the schema the store would have once the
  row exists, so Cedar errors are a `400` at the write.
  `POST /api/iam/roles/validate` runs the same preparation without saving.
- `GET /api/iam/actions` publishes the action vocabulary, grouped by service,
  with each action's applicable resource types and the default roles carrying
  it.
- **Seeded roles are immutable through the API** (`403`).
- **A role with live bindings cannot be deleted** (`409` with the count).
- **Granting names the role by UUID** (`MemberRoleResolver`).
  `GET /api/iam/roles/bindable?nodeType=&nodeId=` lists what can be granted at
  a node: the platform defaults plus every role owned along the ancestor
  chain. The write path verifies the id still exists and is bindable at the
  target node.

### Authored policies

An authored policy is freeform Cedar that an org or project admin writes
directly: a permit or a forbid, any principal, any conditions. Policies live in
`iam_policies` (`PolicyStore`, `POST/GET/PATCH/DELETE /api/iam/policies`) and
compile into the policy set verbatim under `policy-<row uuid>`. The `effect`
column is derived from the text (`CedarAuthoredPolicyInspector`).

- **Containment.** The resource scope must name a
  concrete entity — `resource == X` or `resource in X` — whose ancestor chain
  includes the owner node. An unscoped `resource` is refused. This applies to
  permits and forbids alike.
- **Preserve policy administration.** Authored policies and guardrails reject
  an unconditional `forbid` with an unrestricted principal and an action scope
  that could include `iam:setPolicy`. This structural check does not analyze
  `when` or `unless` conditions, so the admins above can
  [always remove a rule](#the-guardrail-store). Enabling a disabled row
  revalidates its text.
- **Use lowercase UUIDs in Cedar entity references.** Cedar compares IDs as
  strings. Policies, guardrails and roles reject uppercase or mixed-case UUIDs
  with a `400`, including inside conditions. Convert UUIDs copied from API
  responses to lowercase before inserting them into Cedar.
- The candidate is compiled against the live schema at write time, so Cedar
  errors are a `400`. `POST /api/iam/policies/validate` runs the same
  preparation without saving.
- Deleting an org or project removes the policies it owns.
- Decision logs attribute an authored policy to the `policy` tier. A guardrail
  forbid outranks it in attribution.

### System admins

A policy makes someone system admin (`IAM/SystemAdmins.swift`). It allows
`system-admin` and nothing else, belongs to no organization
(`policies.organization_id` is null), and applies to `platform` with the zero
UUID. It names people, says until when, and has no condition. Groups and machines
are refused, and it can't come from files. So no organization's groups, labels or
files can make anyone system admin.

- **The tier-1 policy decides.** `platform-system-admin` permits what
  `principal.isSystemAdmin` says. `IAMPrincipalFacts` loads that attribute from
  the active `role_bindings` rows of these policies, once per request, so an end
  date counts from the moment it passes.
- **The actions** are `platform:readSystemAdmins` and
  `platform:manageSystemAdmins`. Creating a user who is system admin takes the
  second one too. API key restrictions apply to both.
- **One stays.** Changing or deleting the policy, and deleting the person, is
  refused with `409` when nobody would be left who can sign in and has no end
  date. A transaction lock keeps two admins from removing each other. SCIM and
  shared signals can still disable the last one, since the identity provider's
  word counts. `grant-platform-admin` is the way back in.
- **`users.is_system_admin`** remains for one release, for servers that aren't
  updated yet. Database triggers keep it and the policies in step both ways. No
  code reads it. Those servers don't know end dates, so the flag is false for
  someone who is system admin until a date. `IAMNode.platform` has an ID that they
  don't know, because their checks would fail on a policy without an organization.
- **The audit log** gets `iam.platform_admin_granted` and
  `iam.platform_admin_revoked` for each person, whichever way it changed.

### Membership and visibility

- **Bare org membership grants `org:read` and `project:create` — nothing
  else.** Org members do not implicitly see any project; all project access is
  via explicit bindings. The create routes decide `project:create` on the
  organization or the target folder, so a guardrail or a credential
  restriction can stop a member. Both are also in roles (`viewer` and `admin`),
  for service accounts and workloads, which can't be members. Membership does not carry `group:read`:
  listing groups and their members needs `viewer` or above.
- **Creating a resource inside a project grants nothing.** The creator reaches
  what they made through their role on the project, like everyone else, and
  loses it with that role. `created_by` columns are attribution, never an
  authorization input. They name people only and stay empty when a service
  account or a workload acted: the resource event (`actor_type`, `actor_id`)
  and the audit log name the machine.
- **Creating a project or an organization makes the creator its admin**, with an
  ordinary binding written in the same transaction: visible, listable,
  revocable. Without it nobody could manage the new container.
- **Older releases did grant the creator `admin` on each resource** (before
  STR-582). Those bindings stay until an operator removes them with
  [`creator-grants`](../deployment/iam.md#access-left-over-from-creating-a-resource),
  which first lists who would lose access.
- **Reaching a container is not reaching its contents.** An organization-level
  gate admits the caller to the container; each row inside it is still its own
  decision.

### Groups

People, service accounts, VMs, sandboxes and other registered workloads can be in
a group. Whatever names the group then counts for all of them: policies that
allow or block, exceptions, guardrails and custom policies written in Cedar.

- **People are in `user_groups`, machines in `group_machines`.** A row of the
  second names either a service account or a registration. `GroupMembers` reads
  both, and every check, listing and report goes through it.
- **A machine is only in groups of its own organization.** Adding one from
  elsewhere is refused, and so is one whose organization isn't known. Moving a
  project to another organization takes its machines out of their groups in the
  same transaction.
- **A group that an identity provider fills holds people only.** That is a group
  that SCIM made or changed and one that an OIDC provider maps a claim to
  (`GroupManager`). Adding a machine there is refused, and so are mapping a claim
  to a group with machines in it and changing one over SCIM.
- **Nobody edits by hand what a provider decides.** In a group synced over SCIM,
  people can't be added here, and only those the sync didn't add can be removed.
  In a group that sign-in fills, the same goes for people who sign in with that
  provider. `user_groups.source` says who added a person: `manual`, `scim`,
  `sign_in` or both of these, and null when nobody wrote it down. The rule ends
  when the provider can't act any more: no working SCIM token, or a provider that
  is off.
- **Everyone and everything in a group carries its labels** (`GroupMembers.labels`),
  and nobody has labels of their own. Someone in two teams has both values. A VM's
  labels are the ones its policies are decided on, and give it nothing. They
  count in the group's organization only.
- **Changing a group's labels takes `label:manage` on the organization.** That is
  enough for a request that changes nothing else. A synced group can be labeled
  too, and a sync never touches its labels. The history records them with the
  type `group`.
- **Changing the machines takes `group:manage`**, like changing the people. The
  API is `/api/organizations/{id}/groups/{id}/machines`.
- **Servers from before this don't count machines in groups.** Until all of them
  are updated, an answer depends on which one is asked, for blocks as well.

### Project transfers

A transfer (including a parent change in an ordinary project update) requires
`project:transfer` on the project and every ancestor folder it leaves. Folders
that remain ancestors need no additional transfer grant. This prevents a
project-scoped administrator from moving the project out from under an inherited
ceiling. The existing destination organization admin requirement still applies.
The transfer refuses stale source or destination ancestry with `409` and pins
both folder trees against concurrent folder moves through the parent write.

Both the transfer endpoint and project edits return `409` for a move to
another organization while any of the following remain:

- Active policies or role bindings on the project or its resources, including
  policies that block something there, and `admin` grants
  that older releases gave the creators of resources.
- Policies, custom roles or guardrails attached directly to the project.
- Source organization policies, custom roles or authored guardrails that
  reference the project or its resources, including guardrails on folders.

To review active grants on individual resources, call
`GET /api/projects/{projectID}/resource-bindings`. The paged response identifies
each binding, resource, principal and role. It requires `iam:readPolicy` on
the project and filters out resources where you lack that permission.
Use the binding's `id` with
`DELETE /api/projects/{projectID}/resource-bindings/{bindingID}` to revoke that
grant and keep the resource. This requires `iam:setPolicy` on both the project
and the resource. Project membership is managed separately.

Remove blocking grants before moving and grant access under the destination
organization's rules afterward. Disabled rules still count. Expired bindings
and rules inherited solely through the source hierarchy do not block the move.
Moving between folders in the same organization preserves the existing grants.

### Cross-org access

Cross-org access is allowed **only via explicit bindings**: a binding's
principal may live in another org. There is no blanket platform forbid; the
controls are these (`CrossOrgBindingGate`):

- **Writing a binding for an external principal requires `iam:grantExternal`**
  on the resource side. The `admin` role carries it, custom roles can withhold
  it, and a guardrail can ceiling it. "External" means a user with no
  membership in the node's root org, a group owned by another org, or a
  workload that cannot be placed in an organization. A node whose chain
  reaches no org has nothing to be external to.
- **Cross-org grants are loud.** A successful external grant, and the revoke
  that ends one, is recorded as `iam.cross_org_grant` / `iam.cross_org_revoke`
  alongside the `api.request` event. Listings mark external principals rather
  than filtering them: the members and group-grants APIs carry an `external`
  flag, and `who-can` carries `principalExternalToOrg`.
- **Orgs can ceiling it themselves** with the `external_to_organization`
  principal match.
- **Offboarding sweeps are external-aware** (`OffboardingSweep`,
  `RoleBindingService.revokeAll(principal…)`). Leaving an org revokes
  everything held inside that org's subtree and leaves the user's bindings in
  other orgs alone. Deleting a user or group sweeps its bindings across all
  orgs.
- **The creator's grant on a new project or organization skips the gate.** The
  grant that let an external principal create it was the gated one.

## Identity

**INVARIANT: identity names the principal. It never carries authorization.**
Authentication (WebAuthn passkeys, OIDC, sessions, API keys, JWT-SVIDs)
establishes *who*; what they may do is looked up in the stores.

- Sessions are revoked by session epoch, and the
  [SSF/CAEP receiver](../deployment/shared-signals.md) makes revocation
  effective on the next request.
- **Signing in starts a new session** (`Request.beginSession`). The ID the
  browser had before is deleted, so an ID planted there is worth nothing.
- **What stays open is checked again.** A shell, a VM console or a connection to
  a sandbox port can last for hours after its request was allowed. Every 15
  seconds `RequestSignIn` asks the database again whether the user, the session
  or credential it was opened with, and the permission still exist, and closes it
  if not. `req.can` can't do this: it remembers its first answer. A browser's
  session-store read error closes the connection at that check, consistent with
  fail-closed session storage. Other check errors (for example a database restart)
  get three consecutive retries; the fourth in a row closes the connection.
- SCIM- and OIDC-claim-driven group and role sync is **provisioning**: claims
  mutate persistent membership and bindings at login, and requests are
  evaluated from the store. The token is never a standing grant.
- API keys name a user principal and may narrow what that principal can do.
- A CLI login is approved in the browser. API keys and other CLI logins get a
  `403`, because the new login would outlast the one that approved it.
- The login of a command line client can be bound to a key, as described next.

### CLI logins bound to a key

A client can make a key pair and show the public key when it asks for a device
code. The control plane stores its thumbprint with the device authorization and
then with the CLI session (`dpop_key_thumbprint`). From then on both tokens of the login only count together with a **proof** in the `DPoP`
header: a JWT signed with that key for one request, naming its method, address
and access token ([RFC 9449](https://www.rfc-editor.org/rfc/rfc9449)). A leaked
token alone is worth nothing. It can't even end the login: replaying an old
refresh token, like revoking a token, ends the session only if the key signed the
request. A user whose client lost its key can end the login in the web UI.

- **A bound token is refused as a bearer token**, or a thief could simply leave
  the proof out. The refusal is logged as a warning.
- **`DPoPProof` doesn't know CLI sessions.** It checks a request against a
  `DPoPBinding`, so other kinds of tokens can use it.
- **The server's address is part of the binding** (`dpop_server`). A control plane
  may be reached at addresses that no setting names, so a proof has to name the
  address of the login, or one of `STRATO_PUBLIC_URL`, `BASE_URL` and
  `WEBAUTHN_RELYING_PARTY_ORIGIN`.
- **A proof is good for 5 minutes and one use.** Used proofs are remembered in
  Valkey, which fails open like other coordination data: without it, someone who
  records a whole request could repeat that one request for as long as its proof
  is valid.
- **There are no nonces.** A client whose clock is wrong can take the time from
  the `Date` header of the refusal and sign again.
- Clients that show no key get bearer tokens, and such a login stays that way.

`strato login` makes such a key. Logins from CLI versions that didn't stay bearer
tokens until the next `strato login`. After a refusal the CLI signs again once,
with the control plane's time.

On Macs its key is in the Secure Enclave, so a copied `credentials.json` is of no
use on another computer. Programs that run as the same user can still sign with
it. Elsewhere, and in virtual machines, the key is a part of `credentials.json`:
that protects a token that leaks alone, but not a copy of the file.

### Credential restrictions

A credential is issued on behalf of a principal and may carry a
**restriction**. A restriction only subtracts: the effective permission is
`bindings ∩ restriction`. Every API key, pending device authorization, and CLI
session stores one (`restriction_actions`, plus an optional node type and id).

A restriction has two halves:

- **Actions** — guardrail-vocabulary patterns: an exact action (`vm:read`), a
  service wildcard (`vm:*`, which covers actions that ship later), or `*`.
  Matching is `GuardrailRendering.patternsCover`, the same function ceilings
  use. An **empty** list permits nothing, and the write path rejects it. (In
  `GuardrailActions.canonicalize`, empty means the broadest ceiling.)
- **`read`** is a symbolic pattern resolved against
  `IAMRoleRegistry.readActions` at check time, so a read-only key covers read
  actions that ship later.
- **A node scope** (optional) — the credential may only act at or below one
  tree node. Identity-plane *reads* are exempt, because a user record is
  parentless and a scoped credential must still read its own user record. The
  exemption does not extend to `user:update` or `user:delete`.

The API also accepts a **role id** as shorthand for that role's action list.
It is expanded at write time, so later edits to the role do not widen the
credential.

**Enforcement is the evaluator's.** `IAMDecisionEngine` computes whether the
credential covers the action on the resource and sets `credentialRestricted`
in the Cedar request context (only when true). A tier-1 policy denies:

```
@id("credential-restriction")
forbid (principal, action, resource)
when { context has credentialRestricted && context.credentialRestricted };
```

Consequences:

- A restriction refusal is an ordinary decision-log row with tier `credential`
  and a determining policy id.
- A restricted credential binds a **system admin** too, because a forbid beats
  every permit.
- When a ceiling and a restriction both deny, the row is attributed to
  `guardrail` and `determining_policies` names both.
- Every decision made under a credential records `credential_type` and
  `credential_id`, on allows as well as denies.
- A restriction belongs to the credential, not the principal.
- WebSocket upgrades are GETs but decide their real action, so a read-only
  credential cannot reach the sandbox exec attach (`sandbox:exec`), the VM
  console (`vm:viewConsole`), the VM exec attach (`vm:exec`), or the recorded
  command route (`vm:runCommand`).
- Platform surfaces ask `platform:*` actions. A key that should read the audit
  log names `platform:readAuditEvents` or uses `read`. A node-scoped key never
  reaches a platform surface, since the platform is in no subtree.
- `read` includes `org:readAuditLog` and `agent:readEnrollments`, so a read-only
  key of someone who may read the audit log or manage agents can do both reads.

**The backstop outside the evaluator.** `personOnly`, `loginOnly` and public routes
authorize by row scoping, so they name no action for a restriction to
intersect with. `CredentialRestrictionMiddleware` refuses a *restricted*
credential any **mutation** there — which is what stops a `vm:read` key from
minting an unrestricted successor at `POST /api/api-keys`. The same rule covers
handlers that call `markRowScopedAuthorization`. A node-scoped credential that
polls its owner's operation outside its node is refused the same way, and so is
a credential that doesn't cover `vm:runCommand` when it polls a command's result
(`authorizeOwnOperation`). These refusals write a
`credential_restricted` decision row naming the route and the credential; they
are the only credential denials without a Cedar verdict behind them.

**Membership probes do not carry the restriction.** The `?organization_id=`
narrowing filter asks "are you anyone in this organization" rather than the act
being gated, in front of lists that decide every row themselves.

A restriction is stated in the vocabulary of the act (`vm:read`, in project
P), and neither half can be true of `org:read` on an organization. So the
restriction is suspended for this check
(`IAMRequestAuthState.membershipProbe()`) and applied in full downstream. The
bindings half is decided as usual: a non-member is still refused, and a member
holding a narrowed token gets a filtered, possibly empty page.

- A probe writes an `org:read` **allow** attributed to the credential; its
  `path` names the collection route.
- `IAMRequestCache.DecisionKey` includes the restriction, so a suspended allow
  is never reused by a check asked under the restriction.
- Other `requireMember` call sites are not probes; most of them *are* the
  authorization.

### The workload registry

SPIFFE identities become principals by **registration**. The
`workload_registrations` table maps each SPIFFE URI — a lookup key, never
parsed for claims — to what it names:

- **`agent`** — a hypervisor-node agent, by name. The agent mTLS surfaces
  (`AgentMTLSAuthenticator.resolveAgent`) resolve the verified URI through the
  registry. A first-seen agent identity is validated against the trust-domain
  and path rules and then registered. A URI registered to a different
  principal is rejected even with a valid agent path.
- **`service_account`** — a workload authenticating as a `ServiceAccount`, a
  project-scoped resource (`serviceaccount:*` actions) that is also a Cedar
  principal. Policies name it like a person.
- **`workload`** — a directly registered workload; the registration row is the
  principal (`principal_type = workload`). System administrators register
  them (`/api/workload-registrations`), and policies name them.

A VM's or sandbox's **instance identity** is a `workload` row written by its
own create transaction; see [Guest identities](#guest-identities).

The registry listing is paged and filterable (`search`, `kind`, `spiffeId`, `vmOwned`,
`sandboxOwned`). A VM-owned row stores no `display_name`; its label is the VM's
current name, read at query time.

**Organization view.** `GET /api/organizations/{id}/workload-identities` takes
`iam:readPolicy` on the organization and lists service accounts, VMs,
sandboxes, and directly registered workloads with their roles, SPIFFE IDs, and
certificate state.

- A VM, sandbox, or service account the caller cannot read is left out.
- A directly registered workload has no read action, so the organization's
  policy readers see every one registered for it.
- A role is listed without its node where the caller lacks `iam:readPolicy`
  there.
- Authored policies that name an identity count as access, without their name
  when the caller cannot read them. Policies that name no principal are listed
  in `openPolicies`, limited to those the caller can read.

**Organization placement.** A guest belongs to the organization its project is
in now (`WorkloadRegistration.currentOrganizationID`). The row's
`organization_id` is from creation time, and a project transfer does not
change it. A workload that cannot be placed in an organization — a directly
registered workload with a NULL `organization_id`, or a guest whose project
resolves to none — is **external to every organization**, so binding a role to
it requires `iam:grantExternal`.

**Cedar schema.** `Workload` and `ServiceAccount` are principal types beside
`User`. Every role carries four grants sets (users, groups, service accounts,
workloads), and role permits are `is`-guarded per principal type. The
membership-shaped platform policies (`platform-system-admin`,
`org-membership`) are scoped to `principal is User`.

### Outside OIDC issuers for service accounts

A project policy writer can add or remove a trust at
`/api/service-accounts/{serviceAccountID}/oidc-trusts`. Both actions require
`iam:setPolicy` on the project and leave an audit event. Listing trusts requires
`serviceaccount:read` on the account. Each account can have up to 20 trusts.
To change a trust, delete it and create another. Deleting the account removes
all its trusts.

Each trust names one HTTPS issuer, one audience (by default the public origin
of the control plane), one subject and up to 16 additional string claims.
All comparisons are exact. GitHub Actions subjects must include both numeric
IDs, as in `repo:owner@123/repo@456:ref:refs/heads/main`, or the trust must
require a numeric `repository_id` string. This keeps a new owner of a reused
repository name from matching the old trust.

`ExternalOIDCVerifier` looks up the requested account's trusts before it
contacts an issuer. It uses the SSO discovery allowlist and guarded HTTP
client. The discovery document must name the exact issuer. The verifier
checks the signature, requires `exp`, `nbf` and `iat` with 30 seconds of clock
tolerance, and checks all conditions against a single trust.

Each replica caches signing keys per issuer. It refreshes them on demand
after five minutes or when it sees an unknown key ID. Concurrent requests
share the fetch. An unknown key or a failed refresh starts a ten-second
cooldown. During an outage, cached keys expire 15 minutes after retrieval.

The verifier returns a matching trust ID. Token exchange is a separate step
and is not available yet. An outside token alone cannot authenticate an API request.

### JWT-SVIDs as programmatic credentials

Registered workloads can present a **JWT-SVID** as a bearer token on the HTTP
API. Unlike an X.509 SVID it survives hops that cannot carry a client
certificate, which makes it usable from CI and automation.

::: info Opt-in
Off by default (`SPIFFE_JWT_SVID_AUTH_ENABLED`). Requires `SPIRE_ENABLED` and
`SPIRE_SERVER_API_ADDRESS`. Only identities in the configured trust domain are
accepted.
:::

- **Verification** (`JWTSVIDVerification`, `JWTSVIDAuthorityStore`). The
  signature must chain to the trust domain's current JWT authorities, read
  from the SPIRE server's bundle API and cached for
  `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL`. There is no background refresh: the
  cache expires and the next request re-fetches. A token naming an unknown
  `kid` forces an immediate, rate-limited re-fetch, which is how key rotation
  is picked up. Concurrent fetches collapse onto one in-flight request. Only
  asymmetric algorithms are accepted.
- **Audience.** The token must name this control plane (`SPIFFE_JWT_AUDIENCE`,
  default `spiffe://<trust-domain>/control-plane`).
- **Identity, not authorization.** The verified `sub` is a lookup key into
  `workload_registrations` and nothing else. An unregistered identity is
  `401`. A registered one is an ordinary Cedar principal whose access is
  whatever its bindings say. No claim grants anything.
- **Agents are refused** (`403`). Agents authenticate with mTLS and are not
  Cedar request principals.

`Request.actingPrincipal` is the seam: `req.can`, `req.authorize`,
`req.canFilter`, and the default-deny middleware ask for it rather than for a
`User`.

**A machine's roles count on the whole API.** What a service account, VM, or
sandbox may do is up to its bindings, as for a person: it creates, changes, and
deletes resources, follows its operations, and runs commands in guests. Its
name is in the history, audit, and decision logs. Only what is about a person
is closed to it:

- The **person's own surfaces** (`personOnly`: `/api/api-keys`,
  `/api/users/me`, `/api/oauth`).
- **Creating an organization, switching to one, and inviting somebody to one.**
  The first makes the caller its member, the second is a browser's setting, and
  an invitation says who sent it.
- **Creating a SCIM token**, a credential that a person answers for.
- **The platform's own surfaces** (`requirePlatformAction`), since system
  administrator is a property of a user record.

Such a handler calls `requireActingUser` and refuses with a `403` naming the
reason, never a `401`: a client that answers `401` by minting a fresh token
would retry forever. `AuthorizationMiddleware` translates a handler's `401` for
a request carrying a verified JWT-SVID. `MachineAPIAccessTests` walks every
route as a machine with the admin role, so a new route that asks for a person
needs a line there.

A machine principal's organization scope for membership probes comes from
where it is — the organization of a service account's or guest's project, or
the one a directly registered workload was registered for — never from
membership.

**Agent tools that run commands in sandboxes** use a person's API key or a
service account. With a key, a command traces back to a person and stops when
that person loses access. With a service account, it traces back to the
account and stops when its role on the project ends. `sandbox:exec` is in the
operator role, so a machine with that role or a higher one can run anything in
the sandboxes it covers. Give it viewer, or a custom role, when it doesn't need
that. Commands in VMs take a custom role, as they do for people
([in-guest execution](#in-guest-execution-is-never-in-a-default-role)).

Give each tool its own credential. A key can be limited to the one action and
project the tool works in:

```json
POST /api/api-keys
{
  "name": "coding agent",
  "expiresInDays": 30,
  "restriction": {
    "actions": ["sandbox:exec"],
    "nodeType": "project",
    "nodeId": "<project id>"
  }
}
```

Add `sandbox:read` for a tool that lists sandboxes or reads recorded output,
and use `sandbox` with a sandbox id as the node to allow a single sandbox. The
audit events of every command name the key that ran it
([what commands leave behind](./sandboxes.md#what-commands-leave-behind)).

### Guest identities

Every VM and sandbox is a registered principal. Issuing credentials to guests
is covered in [guest identity](./guest-identity.md); this section covers what
the registration means for authorization.

- **A VM** is registered under `spiffe://<trust-domain>/vm/<vm-id>` (id
  lowercased) in its create transaction, and the row is cascade-deleted with
  it. **A sandbox** is registered the same way under
  `spiffe://<trust-domain>/sandbox/<sandbox-id>`. A database check keeps a row
  from naming both.
- The trust domain is the platform's, for every organization, and the URI
  never moves.
- **A fork is a create**: it gets its own registration and none of its
  source's grants.
- **The identity names the guest and grants nothing.** Until an operator
  writes a role binding against the principal, it authorizes nothing. There is
  deliberately no per-guest opt-in switch; the audited, explicit step is the
  binding.
- The hosting agent obtains a short-lived bearer credential naming the guest
  through a placement-checked mTLS route, exposed to the guest at the
  authenticated `/strato/v1/identity` metadata endpoint. Guest minting has its
  own relying-party allowlist, `GUEST_IDENTITY_AUDIENCES`, separate from the
  API's `SPIFFE_JWT_AUDIENCE`.
- **Certificates are separate and opt-in.** `PUT /api/vms/{id}/certificate-issuance`
  (and its sandbox twin) turns on an X.509 certificate under a second name in
  the organization's trust domain, gated on `vm:update` / `sandbox:update`.
  The registration records `certificate_issuance_enabled` and
  `certificate_spiffe_id`. Strato accepts neither that name nor the
  certificate for anything. See
  [guest identity](./guest-identity.md#certificates).

Consequences:

- With `SPIFFE_JWT_SVID_AUTH_ENABLED` on, a process in a guest can present its
  identity to the API. With no bindings, list endpoints return `200` with an
  empty list, because they accept any authenticated principal and then filter.
- `DELETE /api/workload-registrations/{id}` is the **only** revocation lever,
  and it is one-way: nothing re-creates the row.
- `/vm/` and `/sandbox/` are reserved by `WorkloadRegistry.validateRegistrable`,
  alongside `/agent/`, so nobody can hand-register an identity a guest
  lifecycle owns. A `spiffe_id` collision on create is answered by the create
  path redrawing the guest's id.

### Account identity validation

- Account creation and edits share the username, email, and display-name
  grammars. Request DTOs normalize values before checking uniqueness; Fluent
  user middleware validates every new account and each changed identity field.
- An unchanged identity value that predates the grammar does not block
  security-state changes such as disabling an account or invalidating
  sessions.
- SQL length checks use Unicode scalar counts, matching PostgreSQL
  `char_length`.
- OIDC derives email-shaped username claims from their local part and rejects
  claims that cannot satisfy the username grammar. Without an email claim it
  uses a provider/subject digest for a unique reserved `@identity.invalid`
  address and, when no username claim is available, a bounded username.
  Synthetic addresses never participate in verified-email linking.
- SCIM validates creation and replacement and returns protocol `invalidValue`
  errors for malformed input.
- `bootstrap --admin-email` and `--username` follow the same grammar.

## Architecture: the evaluator is in-process

- **Postgres is the only authorization store**: bindings, roles, guardrails,
  authored policies, and the resource tree.
- **Each replica compiles the policy set once and holds it in memory.**
- **The entity-slice loader** (`EntitySliceLoader`) is the security-critical
  component. Per check it gathers the resource's ancestor chain, the
  principal's groups, the applicable bindings along the chain, and
  referenced attributes, and hands them to Cedar. Cedar only knows what it is
  given; a missing edge is an authorization bug.
- **The engine** is [samcat116/swift-cedar](https://github.com/samcat116/swift-cedar),
  which wraps the `cedar-policy` crate via UniFFI and ships prebuilt binaries
  for Linux and Apple platforms.

### Policy-set versioning

`iam_policy_set_versions` is an append-only log. Every change to the platform
policy, guardrails, roles, or authored policies appends a row with a monotonic
`version`, the reason, and who made it. The version appears in every
decision-log entry.

- Changes run inside `withPolicySetChange`, which bumps only when something
  actually changed. The boot-time role reconciliation and the org/project
  delete cascades go through it too.
- Allocation is `max + 1` under a uniqueness constraint, so concurrent bumps
  get two versions.
- Version and change commit in the same transaction.
- `PolicySetVersionCache` holds each replica's view. It refreshes on the
  `policy-set:version` Valkey broadcast and on a 30 s re-read that bounds how
  long a lost message can leave a replica stale.
- Role *bindings* bump nothing; they are read per request.

### The Cedar encoding

The schema, static policies, loader, and compiled-set cache are in
`Sources/App/IAM/Cedar/`.

- **The schema is generated from the role registry** (`CedarSchemaBuilder`):
  one entity type per `IAMNodeType` (folders are `Folder`), the per-operation
  action inventory, and the request `Context`. `credentialRestricted` and
  [`newLabels`](#labels-in-rules) are the
  populated request-side attributes; `mfa` and `sourceIP` are declared but
  unpopulated. A role's or guardrail's own `when` clause is what carries a
  condition.
- **Roles are nested action groups, lower inside higher.** `vm:read` is a
  member of `role:viewer`, and `role:viewer` of `role:operator`, up the chain.
  `CedarSchemaTests` proves every action's group closure equals
  `IAMRoleRegistry.roles(granting:)`.
- **Per-service action groups** (`svc:vm`, …) are the compilation target for
  `service:*` guardrail patterns.
- **Bindings enter as request data, not policies.** The loader flattens the
  principal's active bindings along the ancestor chain into `context.grants`;
  the static role policies test membership in those sets.
- **Policies are data too** (`CedarPolicyMatches`). The loader finds the ones on
  the ancestor chain that name the caller, `IAMDecisionEngine` keeps those that
  cover the action, and `context.policies` lists who they name. Two fixed Cedar
  policies decide: `policies-allow` and `policies-block`. The number of policies
  therefore doesn't grow the compiled set, and a change counts with the next
  request.
- **Only a policy with a `condition` compiles**, to one permit or forbid with id
  `policy-<policy id>`, which asks the context whether its row matched and adds
  the condition. While a replica hasn't compiled it, or can't, the policy gives
  nothing if it allows, and blocks without its condition if it blocks. A write
  that touches a condition bumps the policy-set version.
- **Guardrails compile to `forbid` policies**, one per row, id
  `guardrail-<row id>`. The attach node becomes `resource in <node>` over the
  chain's parent edges. `GuardrailRendering` owns every rendering of a
  guardrail row — the compiled forbid, the write-time report's solver-facing
  permit, and the structural match the store and `who-can` use — as
  projections of one parsed representation.
- **`CedarPolicySetCache`** holds the per-replica compiled set and is
  reconciled on every `PolicySetVersionCache` refresh. The hook is
  level-triggered: it rebuilds whenever the cached set's version differs from
  the observed one. A failed rebuild keeps the previous set.
- **`SwiftCedarEngine`** (behind `CedarEngine`) parses and strictly validates
  the schema and policy set at compile time. A set that fails validation keeps
  the previous one. Policies are parsed individually with their
  assembler-assigned ids (`role-<uuid>`, `guardrail-<id>`, …) so a decision
  can name what decided.

### can-i and who-can

- **`can-i`** — `POST /api/authorization/check`.
- **`who-can`** — `POST /api/authorization/who-can`.

Reading who holds access is administrative: `who-can` and the
arbitrary-principal form of `can-i` require admin over the resource or a
container above it.

**`can-i`** answers from the evaluator, guardrails included, with no admin
fast path.

- The caller-scoped form is the enforcement path itself (`req.can`, which
  records a decision-log row). It accepts only a registry action and IAM node;
  unknown actions and actions that do not apply to the node type are rejected
  before evaluation.
- The arbitrary-principal form (`WhoCanService.can`) decides through
  `IAMDecisionEngine` without recording. A disabled or nonexistent principal
  answers `false`. A *group*, which never makes a request, answers from its
  bindings minus the matcher guardrails that can name one.
- With `explain`, each answer comes with the cause and the policies that allow
  or block it, as in a refusal. **Check Access** on a resource's Access tab
  shows it.

**`who-can`** enumerates from `role_bindings` and the resource tree — an
ancestor walk (`IAMResourceTree`) and a group expansion. `IAMDecisionEngine`
then decides what each candidate can actually do, in a non-recording pass.

- Each answer carries the reason it was included: `binding` (with the policy,
  the role if it is one, the node it was granted on, and the group it was
  inherited through),
  `orgMembership`, or `systemAdmin`. A principal appears once per distinct
  grant.
- Principals from other orgs are reported, not filtered.
- **Ceilings are reflected exactly.** A principal that a guardrail, a policy that
  blocks or an authored forbid neutralises is marked `ceilinged` rather than removed, and a
  `ceilings` section names what constrains the resource.
- **A policy with a condition** is listed for everyone it names and marked
  `conditional`, because the condition is about a request.
- **Authored permits are best-effort.** A reverse lookup cannot invert an
  authored permit's principal scope or conditions. A `policies` section lists
  every enabled permit whose resource scope is on the queried node's chain and
  whose action scope could cover the action, and `authoredPolicyCaveat` warns
  that `principals` is not the whole answer.

### Decision logs

`IAMDecisionEngine` decides; `IAMAuthorizer` enforces and records. Every
decision lands in `iam_decision_logs`, separate from the mutation
[audit log](../deployment/audit-logging.md).

- **Each row records** the canonical `action`, `node_type`, `node_id`, the
  `decision`, the determining policy ids, the tier (`platform`, `guardrail`,
  `credential`, `policy`, `grant`, `default-deny`), the credential the request
  arrived on, the policy-set version, the containing org, and the count of
  conditioned bindings the slice skipped.
- **The determining ids name policies**, not the two fixed ones: `policy-<id>` for
  each policy that decided. So a role given through the API shows up with tier
  `policy`. `grant` means a binding that has no policy yet.
- **Cedar-side failures are verdicts** (`skipped`, `error`). A replica that
  never compiled its set shows up as `skipped` rows.
- **Coverage.** Every check `IAMAuthorizer` evaluates is recorded.
- **Reading.** `GET /api/iam/decision-logs` (`platform:readDecisions`), and
  `/summary`, which buckets by action, verdict, and tier over a bounded window
  (`?sinceHours`, default 24).
- **System admins appear in the log.** They are allowed by the
  `platform-system-admin` policy inside the evaluator. `AuditMiddleware`
  derives its `adminBypass` marker from the determining policy ids.
- Rows are append-only and carry no foreign keys.

**When a policy was last used** is kept apart from this log, in `policy_usage`: the
last day, in UTC, on which each policy and each of its permissions allowed or
blocked something (`PolicyUsage`). All policies that allowed a request count. A
server writes a policy and an action once a day and answers later uses from
memory, so a busy policy costs a set lookup. `policies.usage_since` says from when
on uses were recorded. Checks that only decide what a page shows, such as
`POST /api/authorization/check`, run inside `PolicyUsage.asking` and don't count.
Put a new one there too, or its permission will always look used.

`GET /api/policies/:policyID/usage` compares that with what the policy covers. After
90 days without a change to the policy, it names the actions that nobody used and,
for an allow, gives its permissions without them (`PolicyUsage.reduce`). A set such
as `editor` that was used in part is then written out, so it no longer gets the
actions that later releases add. Nothing applies this by itself.

| Variable | Default | Meaning |
|---|---|---|
| `IAM_DECISION_LOG_ENABLED` | on (off under tests) | Whether rows are written. The retention sweep runs either way. |
| `IAM_DECISION_LOG_RETENTION_DAYS` | `30` | Age at which the cluster-singleton sweep prunes rows. |
| `IAM_DECISION_LOG_MAX_QUEUE_DEPTH` | `2048` | Decisions that may await writing before the excess is shed and counted. |
| `IAM_DECISION_LOG_MAX_BATCH_SIZE` | `128` | Rows written per multi-row insert. |

**Recording is off the request path** (`IAMDecisionQueue`). A bounded buffer
is drained by a single task that writes each batch as one multi-row insert, so
recording holds at most one database connection at a time. An idle drain
writes rows as they arrive; a drain waiting on a connection accumulates a
batch. The drain runs with no service context, so its inserts form their own
trace. Shutdown flushes the queue before the database pools close.

### Enforcement path

Authorization is **structurally default-deny** at `AuthorizationMiddleware`.
Every registered route falls into exactly one class:

| Class | Routes | How it is authorized |
|---|---|---|
| public | Login, health, the agent mTLS surfaces, the SCIM data plane | Explicit allowlist |
| personOnly | API keys, the own user record, OAuth sessions | Row scoping in the handler; machines are refused |
| loginOnly | Operations, fleet runs, the can-i/who-can endpoints | Row scoping in the handler |
| handlerChecked | Everything else | The handler decides through the evaluator |

- A path matching no class is denied. `assertAllRoutesClassified` fails *boot*
  if a route is registered without one, in every environment.
- **Unmatched paths return 403, not 404**, because the middleware denies
  before the router can 404.
- **The handler holds the only check.** It alone knows the exact permission and
  resource. `WorkloadRouteAuthorizationTests` walks every route on a VM or
  sandbox and pins the permission it asks for, so a new one needs a line there.
- **Handler-checked routes are asserted.** After the handler runs, a
  successful request, a WebSocket upgrade included, must have evaluated a
  decision (`req.can`, the evaluator,
  or an explicit `req.markRowScopedAuthorization()` /
  `req.markUndecidedRead()`). A miss is a `500` under `.testing` and an error
  log in production. An empty `canFilter` batch counts as decided.
  `markUndecidedRead()` is only for reference data that describes the
  software.
- **The question is canonical at the edge.** Handlers, list filters, and the
  check API all pass a registry action and a typed IAM node.
- **System admins go through the evaluator.** The `platform-system-admin`
  tier-1 policy allows them, so guardrail forbids bind them and every admin
  allow leaves a decision row.
- **Every list endpoint filters per row** through the evaluator for every
  caller, admins included.
- Shared helpers: `Request.authorizedResource` looks up and authorizes one
  resource; `Request.authorizedSite` wraps it for site and Ceph site routes.
- **A denial is a `403` that names the permission** (#2038). Handlers refuse
  through `Request.authorize(_:on:_:hint:)`, or `Request.refusal(of:on:_:)`
  where something else asked. The body's `refusal` has the permission, a cause
  and the policies behind it, and `reason` says the same in a sentence:

  | Cause | When |
  | --- | --- |
  | `no_policy` | No policy allows it. |
  | `blocked` | A policy or guardrail blocks it. Named only to a caller who may read the policies there. |
  | `credential` | The API key or CLI session doesn't cover it. |
  | `system_administrator` | Only a system administrator may do it. |

  A caller who may not read the resource gets the handler's general text and no
  `refusal`, so a denial never confirms what exists. The same goes for
  `platform-agent-foreign-workloads`. The questions behind the explanation are
  not logged: decision rows are for what the caller tried.

**What remains outside the evaluator:**

- **Rows scoped to their initiator**: `GET /api/operations/:id` for a VM
  command, or after the underlying resource is deleted. Declared with
  `req.authorizeOwnOperation(requiring:on:projectID:)`, which compares the
  project the operation recorded with the credential's node scope. A key limited
  to one project follows what its owner started there and nothing outside it. A
  command's result holds the guest's output, so a key limited to certain actions
  needs `vm:runCommand` among them.
- **API keys** (`/api/api-keys`), which answer only for the caller's own keys.
- **The list-scoping bound in `ProjectVisibility`.** The project-scoped lists
  (`/api/volumes`, `/api/networks`, `/api/security-groups`,
  `/api/floating-ips`, `/api/dns-zones`, and project-scoped `/api/quotas`
  rows) derive a *superset* of the caller's reachable projects from their own
  grants, narrow the row query to it, then decide each project through
  `req.can`. A system admin holds no bindings in the resource tree, so the
  narrowing is skipped for them. It widens only what reaches the
  evaluator, never what the evaluator allows. A bound must come from the
  caller's grants, never from membership rows, or it would hide rows the
  caller holds a real grant on.

**Fail-closed and disclosure rules:**

- **A truncated ancestor chain fails closed.** A chain that does not reach an
  organization (an orphaned intermediate node, a scopeless site) would stop
  matching `forbid (… resource in Organization::"X")` below the break while an
  in-chain binding still permits. The evaluator denies such checks before
  evaluation, system admins included. Repair goes through
  `/api/hierarchy/validate` and `/api/hierarchy/repair`. The three
  rootless-by-design shapes — an organization, a user record, and the
  platform — evaluate normally.
- **A VM or sandbox named in a request *body* answers 404 for both "absent"
  and "forbidden".** The subject of a route (`/api/vms/{id}`) keeps the
  `403`/`404` split. An id in a body — volume attach, security-group attach
  and detach, floating-IP attach — is sweepable, so those sites use
  `Request.reachableVM(_:action:)` and `Request.reachableSandbox(_:action:)`.
  A caller who can see a VM but lacks `update` on it reads `404` there; the
  decision log keeps the distinction. Refusals behind the check may be
  specific (see `ProjectContainment`). Pinned by
  `VMAttachTargetDisclosureTests`.
- **A project named in a create body is authorized before it is looked up.**
  All seven project-scoped creates — VM, sandbox, volume, network, security
  group, floating IP, DNS zone — resolve the project through
  `Request.authorizedProjectForCreate`. A missing project's chain never
  reaches an organization, so every one answers `403`. Pinned by
  `ProjectResolutionTests`.
- **The organization a user has selected decides nothing.** It is a setting of
  the web interface. Someone from another organization who holds a role on a
  project creates and lists VMs and sandboxes there like a member does, and
  someone with no role anywhere lists none.
- **No create infers a project.** Omitting it is
  `400 "projectId is required — name the project to <verb> <kind> in."`. An
  organization is provisioned with a first project named "Default Project";
  the name is a label nothing reads.

### The request-scoped cache

`IAMRequestCache` (`req.iamCache`) memoizes for the life of one request:

- per-caller facts (`IAMPrincipalFacts`: group ids, and for a person the
  system-admin flag and org ids);
- the resolved ancestor chain per node;
- the principal's bindings at each chain node (`IAMBindingFact` snapshots);
- the verdict per `(principal, action, node)`.

A request that asks the same question twice pays for it once. A memoized
verdict still sets the audit flags but is not logged again; its span carries
`iam.cache_hit`.

The bindings memo carries savings across *distinct* questions. Bindings are
role-shaped and action-free, so one `(principal, node)` entry serves every
check whose chain passes through the node. A check whose chain is fully covered
loads its slice without a query.

Nothing is cached beyond the request, so grant and revoke need no
invalidation. A mutation landing mid-request cannot make an earlier decision
wrong: the request was authorized against the state it read.

The ancestor walk also returns the leaf row's IAM-relevant attributes
(`IAMLeafFacts`: `environment`, and a network's project/site nullity). A folder
chain resolves in at most two queries: the materialized
`organizational_units.path` prefetches the rows, while parent pointers stay
authoritative, so a stale path costs a query, never a wrong chain.

### Batch decisions

`IAMDecisionEngine.decide(_ targets:action:built:cache:on:)` decides a batch of
`(principal, node)` questions at once. `Request.canFilter(_:on:)` is the
list-scoping form: pass a page's nodes, get back the subset the caller may act
on. Every read in `EntitySliceLoader` is set-based:

- **Ancestor chains** resolve in one lockstep walk: each tree level is one
  query per node type in the frontier, for the whole batch.
  `IAMResourceTree.resolve(_ nodes:)` is the only walk.
- **Principal memberships** load in three queries regardless of how many
  principals the batch names.
- **Bindings** along every chain come back in at most one query, with the
  predicate grouped as `(type, id-set)` pairs.

Query count therefore depends on the *shape* of a batch — tree depth and node
types — not its size. `IAMBatchDecisionTests` asserts this by counting queries.
Decision rows for a batch are enqueued together.

The single-question forms (`decide(principal:action:node:)`,
`EntitySliceLoader.load(principal:node:)`, `IAMAuthorizer.authorize(…node:)`)
are batches of one, so a list decision and the per-object check agree by
construction.

## Tier-1 platform policies

### The identity plane is a resource type

A user record is `IAMNodeType.user`, a Cedar resource as well as a principal.
Two tier-1 policies decide access:

- `platform-user-self` — `permit (principal is User, action in [user:read,
  user:update, user:delete], resource is User) when { principal == resource }`.
- `platform-system-admin` covers anyone else's record.

Consequences:

- **A user node is parentless.** Users belong to organizations as a set
  (`memberOfOrgs` on the principal entity), so nothing inherits down to a user
  record. `iam:*` actions exclude `User`.
- `GET /api/users` filters per row on `user:read`, so a non-admin gets a `200`
  listing themselves.
- `POST /api/users` (invite) is `platform:inviteUser` on the platform node.
- In the entity slice, a self-check merges principal and resource into one
  entity, and a user standing as the resource carries the principal's required
  attributes (`systemAdmin`, `memberOfOrgs`).

::: warning Guardrails cannot ceiling `user:*`
A guardrail compiles to `resource in <node>`, and nothing is ever `in` a user
record, so an org-scoped forbid on `user:delete` does not fire. Pinned by
`AdminExceptionPathTests`.
:::

### The deployment is a resource type

Surfaces that belong to the installation and to no organization are decided on
`IAMNode.platform`: a parentless singleton (`Platform` in Cedar) with no table
behind it. Handlers ask through `req.requirePlatformAction(_:)`.

| Action | Surface |
| -- | -- |
| `platform:readAuditEvents` | `GET /api/audit-events`, `GET /api/label-changes` |
| `platform:readDecisions` | `GET /api/iam/decision-logs`, its `/summary`, and `GET /api/iam/policy-set/version` |
| `platform:readHierarchy`, `platform:repairHierarchy` | `/api/hierarchy/validate`, `/api/hierarchy/repair` |
| `platform:readOrganizations` | `GET /api/organizations/all` |
| `platform:inviteUser` | `POST /api/users` |
| `platform:readRelease`, `platform:checkRelease` | `GET /api/release` and `GET /api/release/hosts`, `POST /api/release/actions/check-hosts` |
| `platform:readWorkloadIdentities`, `platform:manageWorkloadIdentities` | `/api/workload-registrations`, `GET /api/workload-identity`, `GET /api/workload-identity/hosts` |
| `platform:manageFloatingIPPools` | Changing a floating IP pool that has no organization |
| `platform:manageInboundDNS` | `PUT /api/dns-zones/{id}/inbound` |
| `platform:readSystemAdmins`, `platform:manageSystemAdmins` | The [policies that make people system admins](#system-admins) |
| `platform:manageRules` | Reading, changing or deleting a guardrail or authored policy that denies it at every node above |

**A row with no organization is decided here too, on its own action**:
`agent:*` for an agent or enrollment with no organization, `quota:read` and
`quota:manage` for a quota with no scope, `floatingip:read` and
`floatingip:list` for a pool, and `operation:read` for an operation whose
resource is gone. The list and the item route therefore give one answer.

Only `platform-system-admin` permits anything on this node:

- Only the policies that make people [system admins](#system-admins) apply to it.
  A role, guardrail or other policy that names `platform` is refused, and an
  authored policy that pins it is outside
  every owner's subtree.
- A role, guardrail, or authored policy that lists a `platform:*` action is
  refused, and the action catalog leaves them out.
- **Guardrails cannot ceiling these.** A credential restriction can.

### Agent and network restrictions as policy

- **`platform-agent-foreign-workloads`** — a `forbid` on `agent:manage` and
  `agent:renewCredentials` when the agent hosts a VM, sandbox, or volume
  belonging to another organization and the principal is not a system admin.
  A delegated org admin must not force-offline, deregister, or restart an
  agent carrying another tenant's workloads. Service accounts and workloads
  are never exempt.
  - `Agent.hostsForeignWorkloads` costs a workload inventory, so the
    entity-slice loader fills it in only for
    `IAMRoleRegistry.agentForeignWorkloadGuardedActions` — the same constant
    the policy's action list is built from. The forbid guards its read with
    `has`.
  - The denial is a general `403` without a `refusal`. The decision log names
    `platform-agent-foreign-workloads` as the determining policy.
- **`agent:updateArtifact`** — overriding an agent update's artifact URL. That
  binary is installed and run as the agent on the hypervisor host, a strictly
  larger power than `agent:manage`. It comes on top of `agent:manage`, so
  `platform-agent-foreign-workloads` covers it too. An organization's admins can
  grant it on the organization's own hosts.
- **`agent:renewCredentials`** — giving a registered node a new SPIRE
  identity. Whoever redeems the result can act as the node and read the
  configuration of every workload placed on it, which can include projects that
  someone with `agent:manage` cannot access.
- **`network:announce`** — announcing a network's private subnets outside its
  site. The outside has one routing table for all projects, so the first to
  announce a range keeps others from it.
  `PUT /api/networks/{id}/announcement` checks it on the network **and on its
  site**. The site is the organization's or folder's, so a project's admins,
  who can write roles and policies for the project, cannot grant it to
  themselves. A role that carries it is bound on the organization, or on both the
  site and the project.

No seeded role carries the last three (`IAMRoleRegistry.systemAdminOnlyActions`).

## Explicitly rejected

| Anti-pattern | Where it comes from |
|---|---|
| Primitive roles that auto-absorb all new permissions | GCP basic roles |
| A separate policy language for org-level ceilings | AWS SCPs |
| Silent `AccessDenied` with no indication a ceiling caused it | AWS |
| A bypass control plane that skips the evaluator | Azure storage keys, AWS root |
| Roles or claims carried in identity tokens / SVIDs | — |
| Additive-only evaluation with deny bolted on later | GCP |
| Nested projects; multi-parent resources | — |
| Silent eventual consistency on grant/revoke | — |
