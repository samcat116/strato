# IAM: Cedar-based Authorization

The embedded [Cedar](https://www.cedarpolicy.com/) evaluator is the
authoritative — and only — authorization engine; there is no external
authorization service. This document is how authorization works: the
invariants, the three policy tiers, roles and guardrails, identity, the
evaluator's integration points, and the caches around it. Where something is
marked **INVARIANT**, it is load-bearing: violating it breaks properties the
rest of the design depends on.

The shipped system is summarized in the AuthZ section of
[overview](./overview.md). Why Cedar replaced the earlier SpiceDB deployment,
and the migration that produced today's system — the phases, the
shadow-evaluation history, the pre-cutover audit, and the upgrade constraint
— is recorded in [ADR 0004](../adr/0004-cedar-for-authorization.md).

Site and Ceph site routes share `Request.authorizedSite`, which parses the site
UUID and delegates lookup and authorization to `Request.authorizedResource`.
Network ACL handlers use that generic helper on the owning network after their
explicit user-authentication check. These handlers return the shared 403 reason
`Insufficient permissions for this operation` on denial; malformed UUID and
missing-resource reasons remain specific to the site or network. Additional
agent-management, project-membership and scope checks still apply.

## The shape

```
Org
 └── Folder  (nests arbitrarily; formerly "organizational unit")
      └── Project  (leaf container — never contains another Project)
           ├── VM / Sandbox
           ├── Network
           ├── Volume
           ├── Image
           └── Snapshot  (volume, sandbox, or full-VM checkpoint; references
                          its subject by attribute, not as a parent)
```

- **INVARIANT: one parent per resource.** No DAG, no multi-parent inheritance.
  This keeps "who can reach X" a tree walk and keeps reverse queries cheap.
- **INVARIANT: Folders nest; Projects do not.** A Project is the unit of
  resource containment, quota, and (eventually) billing.
- **INVARIANT: the folder tree is acyclic and at most 32 levels deep.**
  Authorization assembles a resource's whole chain before deciding and refuses
  a chain longer than 64 nodes (`IAMResourceTree.maxDepth`), with or without
  the request cache. The deepest chain is a DNS record: record, zone, project,
  every folder, organization, so 32 folder levels leave room to spare
  (`OrganizationalUnit.maxDepth`, STR-373). Folder create and move check the
  bound and the ancestry inside one transaction under a per-organization
  `folder_tree` advisory lock, so concurrent moves cannot commit a cycle
  (STR-372). Rows written before that are reported by
  `GET /api/hierarchy/validate` (`circular_reference`, `over_depth`) and fixed
  by an explicit move. A folder whose own chain loops fails authorization for
  everyone, so its repair is the operator command `App reparent-folder
  --folder <id> (--parent <id> | --root)`, which runs the same validated move
  without an authorization decision. Nothing picks a new parent automatically.
- **Org, Folder, and Project are themselves resources.** Permissions to
  manipulate them (`project:create`, `iam:setPolicy`, `project:transfer`) flow
  through the same evaluator as `vm:start`. There is no separate
  org-management policy system.
- Legal parentage is declared in a resource-type registry and enforced at
  write time by the API server. A violation is `400 InvalidArgument`, not
  `403` — structural illegality is a type error, not an authorization outcome.
  (The current write-time validation in `Project.validate()` /
  `ResourceQuota.validate()` already behaves this way.)
- **`environment` is an attribute on resources, not a container.** It has no
  inheritance of its own. (The vestigial `environment` object type in the
  SpiceDB schema was never populated and died with the migration.)
- Agents and Sites remain org/folder-scoped resources, as today.

**Evaluation rule — never add a clause:**

```
explicit forbid  >  explicit permit  >  default deny
```

## The three tiers

Every rule belongs to exactly one tier. The tier determines which store it
lives in and who may write it — not which language it's written in. One
language, one evaluator.

| Tier | What | Authored by | Enforced |
|---|---|---|---|
| **0 — Structure** | Legal parentage, resource types | Us (schema) | Write time → `400` |
| **1 — Platform policy** | Non-negotiable `forbid`s | Us | Eval; immutable to customers |
| **2 — Guardrails** | Ceilings on what tier 3 can grant | Org/folder admins | Eval; explained at write time |
| **3 — Grants** | Role bindings (+ conditions, not yet implemented) | Customers | Eval |

## Guardrails (tier 2)

- **INVARIANT: guardrails are `forbid`-only.** A guardrail can never grant.
  Enforce structurally: the guardrail store rejects any `permit` at write
  time, not by convention.
- **The default ceiling is fully permissive.** Ceilings only subtract, so
  every new action we ship is automatically covered by existing guardrails.
- Guardrails attach to tree nodes and inherit downward. All ceilings in the
  ancestry chain apply — they **intersect**; never "nearest wins."
- Both principal-side and resource-side ceilings are the same mechanism —
  which side of the `forbid` is constrained.

### The store (shipped)

`iam_guardrails` (`GuardrailStore`, `POST/GET/PATCH/DELETE /api/iam/guardrails`).
A guardrail is assembled from a fixed matcher vocabulary — the builder — or,
since #610, written directly as a Cedar `forbid`:

| Field | Vocabulary |
|---|---|
| attach node | `organization`, `organizational_unit`, `project` — containers only |
| actions | exact registry actions, `service:*`, or `*` (empty ⇒ `*`) |
| principal match | `any`, `user`, `group`, `external_to_organization` |
| resource match | `any`, `environment` |

**`cedar_text` is the compiled source of truth (#610).** Guardrails join roles
and authored policies on the same model: a write sends **either** the matchers
(the server assembles the forbid) **or** a hand-written `cedarText` — both at
once is a `400`, the same XOR roles enforce for `actions`/`cedarText`. Either
way the stored `cedar_text` is what the policy-set cache compiles verbatim under
`guardrail-<id>`, so what is stored, shown, and enforced is one string. An
`authored` flag records which input produced the row; on an authored row the
matcher columns are inert placeholders and the Cedar text is the whole story. A
hand-authored forbid is held to the guardrail shape — forbid-only, resource
scope contained inside the attach node (the same containment `PolicyStore` gives
an authored policy, but the target is the attach node), and not self-locking —
and compiled against the live schema at write time, so Cedar's own errors are a
`400`, not a row the cache drops at boot (`GuardrailText`). Rows written before
the migration carry a null `cedar_text`; the cache regenerates those from the
matchers, so a ceiling is never missing merely because the column is unfilled.

Notes on the shape, each of which is load-bearing:

- **Forbid-only is enforced three times over**: `GuardrailEffect` has one case,
  so a permit is not constructible in Swift; the store rejects a
  `permit`-shaped request with `400` rather than ignoring the field; and the
  table carries a `CHECK (effect = 'forbid')` on Postgres for anything reaching
  it another way. The invariant is not re-checked downstream, so it has to hold
  at the boundary.
- **Wildcards exist because ceilings must cover actions we have not shipped.**
  A `vm:*` ceiling written today still holds when `vm:migrate` lands. Exact
  action names are validated against the role registry: a ceiling that silently
  protects nothing because of a typo is this store's worst failure mode.
- **`external_to_organization` is what makes cross-org access ceilable** —
  bindings may name a principal from another org by design, and `forbid` is the
  only thing that can take that back. This is why the resource-side shape ships
  in v1.
- **Attach points are containers only.** A ceiling exists to cover what is
  beneath it; on a leaf it would be an ordinary per-resource rule wearing
  tier 2's clothes.
- **An unconditional ceiling over `iam:setPolicy` is refused.** It would outlaw
  its own removal on its own subtree. The rule keys on whether the action
  patterns *match* `iam:setPolicy`, not on the literal `*`: `iam:*` and a bare
  `iam:setPolicy` bolt the same door. Conditioned ceilings over `iam:setPolicy`
  stay legal and useful ("contractors may not set policy here") — someone
  outside the condition can still undo them. Refusing is not a view about
  strict policy — it is refusing to let one write lock an org out
  irrecoverably. For an **authored** guardrail the check is structural and
  deliberately conservative — it fires only on the clearest self-lock
  (unconstrained principal, no conditions, an action scope that could reach
  `iam:setPolicy`). A cleverly conditioned authored forbid can still fence out
  policy administration, but a guardrail is managed by admins of its attach node
  *or any container above it*, so a lower one is always removable from above;
  only one at the org root is truly stuck.
- Guardrails can be **disabled** without being deleted. Ceilings get switched
  off to unblock an incident far more often than they get removed, and the row
  is the record of what was in force.

Evaluation (`GuardrailStore.forbidding`) returns *every* ceiling in the way,
not the first: otherwise removing one guardrail looks like it will unblock a
request the next one still blocks. The store and these semantics shipped
first (migration phase 2); since cutover, guardrails compile into the
evaluator's policy set (#480) and sit on the enforcement path of every
request.

### The write-time ceiling report (shipped, #484)

On a tier-3 binding write, run the symcc analysis: which guardrails narrow the
grant it creates? Every one of them comes back with the response, naming the
guardrail, who set it, and what it takes back:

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

`ceilingedActions` is the point of the shape: the ceiling covers three of
`editor`'s actions and the grant still confers the other thirty. An action is
listed only if the ceiling's action scope covers it **and** it can reach a
resource type the ceiling matches — which is why the symbolic half below asks
about every reachable type rather than stopping at the first that overlaps.

Denying at eval time is correct but produces a mystery; explaining at write
time is what an analyzable policy language buys. Eval-time enforcement is what
*enforces* — the write-time pass only reports. The analysis runs only on
binding/guardrail writes — rare and latency-tolerant — never on the request
path.

**It reports; it does not refuse (STR-110, #864).** It refused until STR-110,
and the two rules disagreed: the evaluator subtracts the ceilinged actions and
leaves the rest of the grant working, while the write-time check rejected the
whole binding over a single overlap. Since roles are broad action groups, one
`forbid vm:stop` on an organization made `operator`, `editor` and `admin`
ungrantable everywhere beneath it — an identical binding was legal to *hold*
and illegal to *create*, and an admin adding a narrow ceiling silently lost the
ability to onboard anyone above `viewer`. Ceilings only subtract, at both ends;
the information the analysis produces is worth surfacing, not worth blocking on.

**What is asked, and of whom.** Bindings are not policies here — they arrive as
`context.grants` (see the Cedar encoding below) — so `GuardrailWriteReport`
first writes the proposed binding as the `permit` it amounts to, then asks
symcc whether that permit and the guardrail (re-emitted as a `permit` — the
solver-facing projection of `GuardrailRendering`, which carries the same
action and resource clauses as the compiled forbid by construction) can both
allow one request. Non-disjoint means the ceiling narrows the grant, and the
counterexample is a concrete request that would be granted and forbidden at
once.

The question is split deliberately:

- **The principal side is resolved from the database**, not symbolically.
  Group and org membership are facts; a solver told nothing about them assumes
  every principal *might* be in every group and reports ceilings that touch
  nothing. A group binding is checked against the group *and* its members,
  because that is how the ceiling reaches them at evaluation time.
- **The action side is resolved from the registry**, which is finite —
  paying a solver for an answer already in `IAMRoleRegistry` would be waste.
- **What is left is genuinely open, and is what symcc decides**: can a resource
  exist beneath *both* the binding's node and the ceiling's attach node,
  carrying the attributes the ceiling matches on? That question does not depend
  on which overlapping action is asked about, only on the resource type, so the
  enumeration is one query per reachable resource type per candidate guardrail
  — complete, not sampled, and not short-circuited: the per-type answers are
  what decide which actions are reported.

**Matcher ceilings only (#610).** The write-time report runs against
matcher-built guardrails. An authored guardrail's principal side is free-form
Cedar this analysis cannot resolve against the database, and resolving it
symbolically would make the solver invent memberships it was never told about
(the very thing the principal-side split above exists to avoid) — so rather
than name a ceiling on a guess, authored ceilings rely on eval-time
enforcement, which is exact and always in force. The trade-off is that an
authored ceiling gives no *write-time* explanation; the eval-time denial still
names it. `who-can`, whose queries are concrete, reflects authored ceilings
exactly without a solver — see below.

**Best effort, but never silently.** `IAM_SYMCC_SOLVER_PATH` (or `cvc5` on
`PATH`) names the SMT solver; the control-plane image ships one. With no
solver — or a failing one, or one too slow — the write is accepted and the
response says so in `analysisUnavailable`, because an empty `ceilings` list
otherwise means both "nothing narrows this grant" and "nobody looked", and only
the first is an all-clear. (The path failed *closed* while it still refused
writes; with nothing being refused there is nothing to fail closed about.)
Readiness deliberately does not depend on the solver either: an outage should
cost explanations, not cycle every replica.

**The report is bounded.** It is one solver invocation per reachable resource
type per candidate ceiling, and ceilings inherit, so a deep node can stack
invocations onto a response whose write has already committed and no longer
depends on them. `GuardrailWriteReport.analysisBudget` caps the whole report;
the budget is checked between invocations, so the worst case is the budget plus
one analyzer timeout. Exceeding it is reported like any other failure to
answer, not as an empty list.

**Two carve-outs**, both at the call sites — neither runs the analysis at all:

- **Creator bindings** on resource create. The create was already authorized
  through the evaluator, guardrails included, and a solver round trip on every
  resource create is exactly the request-path cost this design rules out.
- **Provisioning** (OIDC claim sync, SCIM, invite redemption, bootstrap). It
  runs at sign-in, where there is no one to read the explanation and no
  response body to carry it.

**Both directions are accepted, and each reports the other.** Subtracting from
existing grants is precisely a ceiling's job, and a ceiling that could not be
imposed until every grant beneath it had been cleaned up first would be useless
during the incident it was written for — so a guardrail write returns the
bindings it now shadows (`shadowedBindings`). A binding write returns the
ceilings that narrow it (`ceilings`). Same relation, both directions, and each
write is logged with what it changed.

The seeded role-nesting invariant `viewer ⊂ operator ⊂ editor ⊂ admin` is
checked directly by `CedarSchemaTests.seededRoleChainNested`;
`SwiftCedarEngineTests.roleActionEnumeration` evaluates the actual assembled
role policies. Solver coverage remains on conditioned guardrails and write reports.

## Grants (tier 3)

### The bindings table is the policy store

Customers write role bindings through a template plus a fixed condition
vocabulary (`mfa`, `ip_range`, `expires_at`, `tags`/`environment`) — never
free-form Cedar text. Of that vocabulary **only `expires_at` is implemented**;
see "Conditions are not implemented yet" below.

```
(principal_type, principal_id, role_id, node_type, node_id,
 condition, expires_at, created_by, created_at)
```

- Principals: users, groups, service accounts, and registered workloads
  (issue #491). The machine principal types hold nothing by membership — no
  groups, no orgs — so every grant they have is an explicit, listable binding,
  and an external-principal guardrail always covers them.
- Nodes: any tree node — Org, Folder, Project, or an **individual resource**.
  Resource-level bindings exist from day one.
- Many-to-many. The one-parent rule constrains *resources*, never principals.
- **Role identity is always a UUID.** `role_id` is a Postgres UUID naming an
  `iam_roles` row; request DTOs accept UUIDs only. Names and historical
  membership literals are not decoded on reads or writes.
- **`role_bindings` is the sole grant store.** Project user grants and group
  grants have no relational mirror tables. `user_organizations` remains
  because bare organization membership is an identity fact; its nullable
  `role_id` is display metadata and never an authorization input.
- **Which nodes have a write surface.** Org grants go through the org members
  API, project grants through the project members/groups APIs, and folder
  grants through `/api/organizations/{orgID}/ous/{ouID}/members` and
  `…/groups` (STR-109) — the endpoint that makes "this team administers
  everything under `engineering`" expressible as one grant instead of an
  org-wide role or a copy per project. Resource-level bindings are still
  written only by the creator-binding path; there is no customer-facing
  endpoint to author or revoke one individually.
- **Every binding has a nullable `expires_at`.** TTL is a property of the
  grant primitive, and it is enforced — expiry is applied at *read* time by
  `QueryBuilder<RoleBinding>.active()`, on every path that *decides* from
  bindings, rather than by a sweep. The write and sweep paths deliberately do
  not filter: `grant` must find an expired row to refresh rather than duplicate
  it, and revoking one must still delete it.
- Bindings are written in the same database transaction as the resources they
  protect — **and removed in it**. The table carries no foreign key to the node
  it names (an id there may be a resource the database never joins against), so
  nothing reclaims a binding whose node is gone: each delete path revokes its
  own node's bindings, including the child nodes that cascade with the row —
  `RoleBindingService.revokeAll(nodeType:nodeID:)`, or `ResourceBindingCleanup`
  for the nodes that take others with them: VMs and sandboxes take their
  snapshots, a project takes its images, networks, security groups, floating
  IPs, DNS zones and records, volumes and snapshots, and service accounts, and
  a folder or organization takes the projects under it (STR-137). A path that
  forgets leaks rows permanently (STR-112). The same applies to cascading
  *principals*, whose held bindings are orphaned by the mirror-image mechanism:
  a project takes its service accounts, an organization its groups and directly
  registered workloads. `ResourceBindingCleanup` declares both parent→child
  sets and its tests hold the declarations against the real `ON DELETE CASCADE`
  foreign keys, transitively, so a new cascading child — node or principal —
  fails the build rather than leaking quietly. It is also why **node ids are
  never reused**: with UUIDv4 they cannot be, and an orphaned binding on a
  recycled id would silently start granting again.

### Conditions are not implemented yet (STR-108)

The `condition` column exists so the vocabulary above needs no schema change,
but **nothing compiles a condition into the Cedar `when` clause**. The entity
slice therefore *skips* any binding carrying one — flattening it as if it were
unconditional would turn a restricted grant into an open one — so a conditioned
binding grants nothing at all.

That is fail-closed, and it stays as defence in depth. What was missing was any
signal at the write boundary: a conditioned row referenced a live role, was
unexpired, sat on the right node, and was indistinguishable from a working
grant in every members/bindings listing while conferring no access. So the
schema now refuses it — `CHECK (condition IS NULL)`, installed by
`RejectConditionedRoleBindings`, which also deletes any pre-existing
conditioned row (they granted nothing, so no access changes) and logs the
count. No API ever exposed the field; direct SQL was the only way in.

Environment- and MFA-shaped restrictions are expressible today, just one tier
up: a custom role's advanced `cedarText` may carry arbitrary `when` clauses
(see "Roles are rows"), and guardrails can fence an environment from above.
Binding-level conditions become real work the day someone compiles them —
until then the constraint is what keeps the gap from looking like a feature.

### Roles are global action groups

Every API operation is a named Cedar `Action` (`vm:start`, `volume:attach`,
`project:transfer`, `iam:setPolicy`, …). A **role is a named, curated action
group**; roles nest so each implies the ones below:

```
viewer   ⊂  operator  ⊂  editor  ⊂  admin
```

| Role | Contains (illustrative) |
|---|---|
| `viewer` | `*:read` except the integration reads below, `floatingip:list`, `serviceaccount:list`, `image:download` |
| `operator` | viewer + `vm:start/stop/restart/pause/resume/migrate`, `sandbox:exec` |
| `editor` | operator + `*:create/update/delete`, `volume:attach/snapshot/…`, `vm:viewConsole` |
| `admin` | editor + `iam:setPolicy`, `project:transfer`, `quota:manage`, `group:manage`, `folder:create`, `agent:manage`, `webhook:*`, `ssf:*`, `scim:*`, `registrycredential:manage` |

**An organization's integrations have actions of their own (STR-410).**
Webhooks, SSF streams, and SCIM tokens are not IAM nodes, so each decides
`<service>:read` or `<service>:manage` on the organization. Their reads are in
`admin`, not `viewer`: a webhook URL often embeds the receiver's token,
delivery history carries payloads from every project, and the other two
describe how accounts are provisioned and revoked. Registry pull secrets decide
`registrycredential:read` (`viewer`, since only the host and username come
back) and `registrycredential:manage` (`admin`) on the project. None of these
is implied by `org:read`, `org:update`, or `iam:setPolicy`, so a custom role or
restricted credential that relied on those needs the new action added.

**Every action in the vocabulary is one something checks (STR-410).** Nine that
nothing asked are **retired**: `vm:list`, `sandbox:list`, `volume:list`,
`image:list`, `network:list`, `loadbalancer:list`, `securitygroup:list`,
`dns:list`, and `serviceaccount:impersonate`. A guardrail on
one looked like protection and did nothing. The lists were retired rather than
enforced because each already decides `:read` on every row; also asking `:list`
would refuse the list to a credential that may read everything on it (STR-203).

Retired actions are gone from the seeded roles, the catalog, and `can-i`. A new
guardrail that names one is refused with the reason. A role or credential
written with one alongside live actions sheds it, so existing automation and
edits of older roles keep working; hand-written role text may keep the name, which
grants nothing and is left out of the role's action list. They stay declared in the Cedar schema, in
`IAMRoleRegistry.retiredActions`, and **must not be deleted from it**: a stored
row that names an undeclared action fails validation, and the policy-set cache
drops the whole row, which for a guardrail means every ceiling in it.

`volume:restore` was the tenth until restoring a volume existed (STR-12). It is
live again, in `editor`. Roles whose action list shed it need it added; a
guardrail or hand-written role text that still names it takes effect again.

`volume:export` is separate from `volume:snapshot`, because an export copies the
volume's data out of its storage pool. Making a volume from an export needs
`volume:clone` on the volume it came from.

A few actions are deliberately in **no** seeded role: `project:create` (bare
org membership grants it), the identity-plane `user:*` set,
`agent:updateArtifact`, `agent:renewCredentials` and `network:announce` (reached
through the tier-1 policies), the deployment's
own `platform:*` set (see "The deployment is a resource type"), and in-guest
execution — see below.

Roles are **global** (one set across all resource types), not per-service;
narrow per-type roles can be added later if needed. This is deliberately not
GCP's basic-roles mistake: membership is a curated, reviewable schema change —
new actions join roles by explicit decision, never by default. (Ceilings are
the opposite: subtractive and automatically covering, per tier 2. The
asymmetry is intentional.) The implication-nesting direction is checked by the registry subset contract
and actual role-policy evaluation described above; it is easy to get backwards.

Today's environment roles (`environment_manager`, deployer, approver) are
expressed as an environment-scoped restriction rather than a role per
environment, consistent with environment-as-attribute. The intended end state
is a **conditioned binding** (e.g. `editor` on a project where
`resource.environment == "staging"`); until conditions are implemented
(STR-108, above) the same restriction is written as a custom role whose
advanced `cedarText` carries the `when` clause, bound normally.

### In-guest execution is never in a default role (#804)

Running a command inside a VM's guest is two actions, `vm:exec` (interactive
session) and `vm:runCommand` (non-interactive, output captured), and **no
seeded role carries either**. They are reachable only through a custom role
somebody wrote on purpose, or through the tier-1 `platform-system-admin`
policy.

Both are root-on-VM. That is not the shape of `vm:start`, and folding them into
`editor` — or even `admin` — would mean a binding written at the org for one
reason silently conferring a shell on every VM in every project beneath it,
including projects created long afterwards. An org admin can still reach exec;
they hold `iam:setPolicy` and can author the role. The difference is that they
have to do it, and the binding row is then a listable answer to "who has a
shell on this fleet, and who gave it to them". That is the substance of
"granted explicitly rather than inherited", without a second inheritance rule
that would apply to one action and confuse every reader of the other hundred.

The split between the two is about **attribution, not privilege**.
`vm:runCommand` is not a lesser `vm:exec` — a one-shot `sh -c` is a shell. What
differs is what the platform can say afterwards: a non-interactive run carries
its exact argv and captured output in a durable payload linked to the stored
operation, so each invocation is a discrete, attributable row, while an
interactive session is a byte stream the control plane never parses. Two
actions let an organization say "automation may run recorded commands here,
humans may not hold unrecorded shells"; one action cannot express that. Both
ride the `vm` service group, so an existing `vm:*` ceiling covers them with no
edit.

Sandboxes keep a single `sandbox:exec` (in `operator`), and the asymmetry is
intended: a sandbox is an ephemeral, project-scoped unit of compute that exists
to be executed in, and its whole lifetime is the blast radius. A VM is a
durable machine holding durable data. `sandbox:exec` also covers connecting to
a port inside the sandbox (STR-318), because a command there can do the same.

**Both route shapes derive the verb.** `AuthorizationMiddleware` maps a
method and path to a canonical action for the two resource-mapped prefixes, and its
defaults are weaker than in-guest execution: an unlisted POST subpath falls
back to `update`, an unlisted GET to `read`. That matters because the two
halves arrive in different shapes — the interactive attach is a WebSocket
*upgrade*, so a GET (`…/exec/:sessionID/attach`, generalizing the sandbox
route), while the recorded run is a POST under `…/actions/run`. So the verb
list is consulted for GET as well as POST, and an `/actions/<verb>` subpath is
read one segment deeper. Without the first, an exec WebSocket would be gated on
`vm:read` — a *viewer* permission; without the second, on `vm:update`. Neither
backstop would have complained: the verb list never fired on a GET, and the
`assertHandlerEvaluated` check returns early for `.switchingProtocols`. A GET whose subpath is not a registered verb (`/status`,
`/operations`, `/console`, snapshot listing) still reads.

### Roles are rows, defaults included (shipped with #604/#605)

The four roles above are not a Swift enum: they are rows in `iam_roles`,
seeded with fixed well-known ids and reconciled from the code registry at boot
(`RoleRegistrySync`). Custom roles are ordinary rows alongside them. One
machinery, so a custom role compiles, binds, and shows up in `who-can` exactly
the way `admin` does.

A row's `cedar_text` is the source of truth for what it grants — compiled into
the policy set verbatim under the id `role-<row uuid>` — and its `actions`
column is *derived* from that text on every write, never sent by the client.
The derivation parses the policy and reads its action scope off Cedar's EST
(`CedarPolicyInspector`), so a role cannot say one thing to the evaluator and
another to the catalog or the editor.

**Ownership scopes a role.** `owner_type` is `platform` (the seeded defaults,
with a zero-UUID sentinel owner), `organization`, or `project`. A role is
bindable on its owner and everything beneath it, and nowhere else — the same
containment the ancestor chain already gives bindings and ceilings. That
containment is one predicate (`IAMRoleOwnerType.ownerIDs(along:)`): the
bindable listing filters with it and the grant path validates against it, so a
new owner type cannot be bindable by one and invisible to the other. Deleting
an org or project removes the roles it owns.

**The role API** (`/api/iam/roles`, issue #605) is admin-gated on the owner
(`iam:readPolicy` / `iam:setPolicy`), the same gate guardrails use. A write
takes **either** an action list — the server generates the canonical permit —
**or** hand-written `cedarText` for the cases an action list cannot express
(`resource.environment == "staging"`, an MFA condition). Advanced text is held
to the role shape, and only that shape:

- **permit-only** — a `forbid` here would be a ceiling invisible to the
  guardrail API;
- **unconstrained principal scope** — bindings decide who holds a role;
- **enumerable action scope** (`action in [...]`, all from the registry) — an
  action list that silently grew with the next release is exactly what the
  curated registry exists to prevent;
- **its own grants fields, both of them** — the permit must be gated on this
  role's bindings and no other role's, or it would grant to everyone.

Everything else is left alone, and the candidate is compiled against the
schema the store *would* have once the row exists, so Cedar's own errors
surface as a `400` at the write instead of as a role that silently grants
nothing after the next boot. `POST /api/iam/roles/validate` runs the same
preparation without saving (the editor's compile button), and
`GET /api/iam/actions` publishes the action vocabulary — grouped by service,
with each action's applicable resource types and the default roles carrying
it — so the picker can never offer something the write path would reject.

Seeded roles are immutable through the API (`403`): they are reconciled from
the code registry, and an edit would be reverted at the next boot. A role with
live bindings cannot be deleted (`409` with the count) — dropping it would
silently revoke whatever those bindings grant, with nothing in the bindings
list to show it happened.

**Granting names the role only by UUID** (`MemberRoleResolver`, STR-229).
`GET /api/iam/roles/bindable?nodeType=&nodeId=` lists what can be granted at a
node — the platform defaults plus every role owned along the ancestor chain —
and the member endpoints accept the selected row id. The write path verifies
that the id still exists and is still bindable at the target node. Role names
are display data only: they are returned beside the id in grant listings, but
are never decoded as grant input or stored as policy identity.

### Authored policies (shipped with #606)

Where a role is a permit whose principal side is decided by its bindings, an
**authored policy** is freeform Cedar an org or project admin writes directly:
a permit or a forbid, any principal, any conditions, stored in `iam_policies`
(`PolicyStore`, `POST/GET/PATCH/DELETE /api/iam/policies`). It compiles into
the policy set verbatim under the id `policy-<row uuid>`, beside the role
permits and guardrail forbids, and its `effect` column is *derived* from the
text (`CedarAuthoredPolicyInspector` reads it off the EST) rather than sent by
the client. Decision logs attribute an authored policy to the `policy` tier on
either side of a verdict — an authored forbid that denied, or an authored
permit that allowed — though a guardrail forbid still outranks it in
attribution.

**Containment is the one structural rule (v1).** The policy's resource scope
must name a concrete entity — `resource == X` or `resource in X` — that sits
inside the owner's subtree: the named resource's ancestor chain has to include
the owner node. So a project admin can hand out (or fence off) access within
their project and nowhere else, and an unscoped `resource` — which would reach
every resource of a type across every org — is refused. The principal scope is
unrestricted; who a grant reaches is the admin's call within their subtree,
cross-org included. This applies equally to forbids. The candidate is compiled
at write time against the live schema, so Cedar's own errors surface as a `400`
instead of the row being dropped at the next boot; formal (symcc-based)
containment analysis is #484's follow-up. `POST /api/iam/policies/validate`
runs the same preparation without saving. Deleting an org or project removes
the policies it owns.

Because a reverse lookup cannot invert an authored **permit**'s principal scope
or conditions, `who-can` reports those **best-effort**: a `policies` section
lists every enabled permit whose resource scope is on the queried node's chain
and whose action scope could cover the action (matched off the EST), and an
`authoredPolicyCaveat` flag warns that `principals` is not the whole answer
wherever such a permit is in force — someone the list does not name may also be
able to act.

**Ceilings are reflected exactly (#610).** A `who-can` query fixes the action
and the node, so a *forbid* — a guardrail or an authored forbid policy — is
concrete and needs no solver: `who-can` decides through `IAMDecisionEngine`
for each granted principal it enumerates (a non-recording pass, so the
reverse lookup does not flood the decision log) and marks the ones a ceiling
neutralises `ceilinged`, alongside a `ceilings` section naming what
constrains the resource. `WhoCanService.can` returns the same engine's
verdict outright, so it agrees with the enforcer by construction. This is why authored *forbids* left
the best-effort caveat above — only permits, which widen access, remain
un-invertible. Marking rather than filtering is deliberate: an admin auditing
"who can reach this?" needs to see both a ceilinged grant and a live one. This
is what #484 unblocked for guardrails — the symbolic machinery is for the
subtree-quantified write-time report; the concrete reverse lookup only needed
the compiled set. Guardrail DTOs also carry their `cedar_text` so the UI can show
the Cedar a ceiling compiles to.

### Membership and visibility

- **Bare org membership grants `org:read` and `project:create` — nothing
  else.** Org members do not implicitly see any project; all project access is
  via explicit bindings. (This deliberately reverses the pre-Cedar
  behavior.) The create routes decide `project:create` itself, on the
  organization or the folder the project goes in, so a guardrail forbidding
  it or a credential without it stops a member. Membership does not carry
  `group:read`: listing groups and their members needs `viewer` or above.
- **Creating a resource writes an ordinary binding for the creator** in the
  same transaction — visible, listable, revocable. There is no implicit,
  un-revocable `owner` relation living on the resource. This also fixes
  today's quirk where a member-created project had no administrator besides
  org admins. An offboarding sweep revokes a departing user's bindings.

### Cross-org access (shipped, #485)

Cross-org access is allowed **only via explicit bindings**: a binding's
principal may live in another org. Because `forbid` always wins and cannot be
permitted through, there is no blanket platform forbid on cross-org access;
the controls are these (`CrossOrgBindingGate`):

- **Writing a binding for an external principal requires `iam:grantExternal`
  on the resource side**, evaluated like everything else — the admin role
  carries it by default, custom roles can withhold it, and a guardrail can
  ceiling it away. "External" means a user with no membership in the node's
  root org, or a group owned by another org; the root resolves through the
  same ancestor walk the entity slice uses, and a node whose chain reaches no
  org has nothing to be external to.
- **Cross-org grants are loud.** A successful external grant (and the revoke
  that ends one) is recorded with a distinct audit event
  (`iam.cross_org_grant` / `iam.cross_org_revoke`) alongside the generic
  `api.request` record, and every listing surface marks external principals
  rather than filtering them: the members and group-grants APIs carry an
  `external` flag (rendered as a prominent badge in the UI), `who-can`
  carries `principalExternalToOrg`.
- The **resource-side guardrail shape shipped in v1** so orgs can ceiling it
  themselves ("nothing in this subtree is reachable by external principals" —
  the `external_to_organization` principal match).
- The entity-slice loader and `who-can` handle external principals by
  construction (the chain's org is never a principal filter). The
  **offboarding sweeps** are external-aware in both directions
  (`OffboardingSweep`, `RoleBindingService.revokeAll(principal…)`): leaving
  an org revokes everything held *inside that org's subtree* — not just the
  org node, since a leftover project binding would silently keep working as
  ungated cross-org access — while deliberately leaving the user's bindings
  in other orgs alone (those are the other orgs' explicit grants); deleting a
  user or group sweeps its bindings across **all** orgs, never assuming they
  live only in the principal's own.

Creator bindings are the one deliberate exception to the write-time gate: a
resource created by an external principal (who necessarily already holds an
explicitly gated grant) gets its creator binding without a second
`iam:grantExternal` check — the grant that let them in was the loud, gated
one.

## Identity

**INVARIANT: identity names the principal. It never carries authorization.**
Authentication (WebAuthn/passkeys, OIDC, sessions) establishes *who*; what
they may do is looked up in stores we can mutate in milliseconds. These parts
of the current system are unchanged by the migration:

- WebAuthn/session identity, session-epoch revocation, and the SSF/CAEP
  receiver (revocation effective on the next request).
- SCIM- and OIDC-claim-driven group/role sync is **blessed as provisioning**:
  claims mutate persistent membership/bindings at login time and are evaluated
  from the store per-request — the token itself is never a standing grant.
- API keys name a user principal and may narrow what that principal can do
  (below). The short-lived-credential successor path is JWT-SVIDs (below),
  which sits alongside them rather than replacing them.

### Credential restrictions (STR-115)

A credential is issued **on behalf of** a principal and may carry a
**restriction** in the ordinary action and node vocabulary. The restriction
only ever subtracts: the effective permission is `bindings ∩ restriction`.
There is no spelling of a restriction that grants anything, which is what keeps
the invariant above true — the credential still names a principal, it just
declines some of what that principal can do.

A restriction has two halves:

- **actions** — guardrail-vocabulary patterns: an exact action (`vm:read`), a
  service wildcard (`vm:*`, which covers actions shipped after the credential
  was minted), or `*`. Matching is `GuardrailRendering.patternsCover`, the same
  function ceilings use, so a restriction and a ceiling can never disagree
  about what a pattern names. An **empty** action list permits nothing, and the
  write path rejects it — note the deliberate asymmetry with
  `GuardrailActions.canonicalize`, where empty means the broadest *ceiling*.

  One pattern is this vocabulary's own: **`read`**, resolved against
  `IAMRoleRegistry.readActions` at check time. It has to be symbolic rather than
  an expansion stored on the row, because `readActions` is derived from action
  *names* precisely so an action shipped later lands on the right side by
  default — a credential holding today's expansion would 403 on next release's
  `dnsrecord:read` under a forbid nobody wrote. A key minted read-only therefore
  stores the symbolic `read` pattern rather than today's expanded action list.
- **a node scope** (optional) — the credential may only act at or below one
  tree node. Identity-plane *reads* are exempt from this half: a user record is
  parentless, so a project-scoped credential could otherwise not read its own
  user record. The exemption stops at reads — extending it to `user:update` and
  `user:delete` would make the identity plane the one global surface a
  project-scoped token could still mutate.

The API also accepts a **role id** as sugar for that role's action list. It is
expanded at write time, not stored as a reference: a credential must not widen
because somebody later edited the role it was minted from.

**Enforcement is the evaluator's**, not a middleware's. `IAMDecisionEngine`
computes "does this credential cover this action on this resource?" per check
and puts the answer in the Cedar request context as `credentialRestricted`; a
tier-1 policy does the denying:

```
@id("credential-restriction")
forbid (principal, action, resource)
when { context has credentialRestricted && context.credentialRestricted };
```

Three things fall out of it being a real `forbid` rather than a Swift
short-circuit. A restriction refusal is an ordinary decision-log row with a
tier (`credential`) and a determining policy id. A restricted credential binds
a **system admin** too, because a forbid beats every permit including
`platform-system-admin` — otherwise the narrowest credential in the system
would be the most powerful one whenever an admin held it. And guardrails cover
credentials for free, since both are forbids over the same actions; when a
ceiling and a restriction both deny, the row is attributed to `guardrail` — the
ceiling denies this request and every future one from anybody, the restriction
denies only this token — and `determining_policies` names both.

The context attribute is emitted **only when true**, so an unrestricted
request's context is byte-identical to what it was before restrictions existed.

Every decision made under a credential records `credential_type` and
`credential_id`, on allows as well as denies, so "what has this token been
doing" is a query rather than an inference.

Every API key, pending device authorization, and CLI session stores this
restriction directly. `restriction_actions` is required; the optional node
type and id carry the subtree half when present. STR-227 backfilled historical
credentials before dropping their scope arrays, including preserving malformed
or empty historical rows as deny-all restrictions.

Folding credential restrictions into the evaluator tightened three things a read-only credential
could previously reach on a safe method, all of them the defect rather than
collateral: the sandbox exec-attach WebSocket (`sandbox:exec`, a GET), the VM
console upgrade (`vm:viewConsole`, an editor action — and CLI sessions, which
the hand-written scope carve-out never checked, are now covered by the same
path), the VM exec-attach WebSocket (`vm:exec`, also a GET), and the recorded
command route (`vm:runCommand`).

A fourth follows from the same rule but surfaces differently, and operators
driving enrollment tooling with a read-only credential need to widen it before
upgrading. `GET /api/agent-enrollments` is the one list in the app whose read is
gated on a write-shaped action (`agent:manage`, matching the item routes), so a
read-restricted credential now matches no row — and a filtered list answers with
an **empty page, not a 403**, which is indistinguishable from "there are no
enrollments". Giving the listing a read-shaped action of its own would fix the
shape, but it would also widen which principals may see enrollments; that is a
binding question, and it belongs with the `require*`-helper audit rather than
with the credential model.

**One backstop remains outside the evaluator**, and it is deliberate.
`loginOnly` and public routes authorize by row scoping rather than by deciding,
so they name no action for a restriction to intersect with;
`CredentialRestrictionMiddleware` refuses a *restricted* credential any
**mutation** there, which is what stops a `vm:read` key from minting an
unrestricted successor at `POST /api/api-keys`. The same rule covers
`markRowScopedAuthorization`, the handler-side helper that satisfies the
default-deny assertion without a Cedar decision. Those refusals write a `credential_restricted`
decision row naming the route and the credential, so they remain attributable
(STR-116); they are the only credential denials without a Cedar verdict behind
them.

**A substituted question does not carry the ceiling (STR-203).** Two
enforcement points ask something other than the act they are gating, because at
that moment there is nothing yet to gate. `AuthorizationMiddleware` answers a
collection route — `GET /api/vms`, `POST /api/sandboxes` — with
`view_organization` on the caller's acting organization, "are you anyone here at
all", and leaves the real work to the handler: `canFilter("vm:read")` per row for
a list, `create_resources` on the resolved project for a create. The
`?organization_id=` narrowing filter does the same, in front of five lists that
then decide every row themselves. A restriction, though, is stated in the
vocabulary of the *act* — `vm:read`, in project P — and neither half of that can
be true of `org:read` on an organization: a project never appears in an
organization's ancestor chain, and `vm:read` does not cover `org:read`.
Intersecting a restriction with the substituted question therefore denied it
twice over, and a project-scoped token got a 403 on `GET /api/vms` while
succeeding on `GET /api/vms/{id}` and `POST /api/vms/{id}/start` underneath it —
the two resource families answering the same question in different shapes, since
`/api/volumes` and `/api/networks` are handler-checked and filtered the same
caller to a 200 all along.

So the ceiling is suspended for those two checks and applied in full downstream,
where there is an act to apply it to. **This is not a bypass**: the bindings half
is decided exactly as before, so a *non-member is still refused* — what changes
is only that a member holding a narrowed token reaches the handler and gets a
filtered, possibly empty page. The suspension is spelled
`IAMRequestAuthState.membershipProbe()`, and the derived state shares the
request's audit-flag boxes (an admin-policy allow through a probe is still
recorded) and keeps the credential reference (the probe's decision row is still
attributed). The other ~24 `requireMember` call sites are untouched, deliberately:
most of them *are* the authorization, and the narrowing filter is safe here only
because a narrowing can subtract rows and never add them.

Two consequences to know. A probe writes an `org:read` **allow** attributed to a
credential whose restriction does not permit `org:read`; its `path` names the
collection route it came from, which is how to read it in the log. And
`IAMRequestCache.DecisionKey` carries the restriction as part of a decision's
identity, so a suspended allow can never be reused later in the request by a
check that was asked under the ceiling.

A restriction belongs to the credential, not the principal, so it survives an
impersonation: a user acting as a service account through a restricted key
stays restricted.

Admin surfaces are covered too (STR-410). They ask `platform:*` actions, so an
administrator's `vm:read` key no longer reaches the audit log. A key that should
read it names `platform:readAuditEvents`, or uses `read`. **This is a
tightening**: a key with an action list and no node scope used to reach every
admin read. A node-scoped key never reaches one, since the platform is in no
subtree.

### The workload registry (issue #491)

SPIFFE identities become principals by **registration**, never by parsing.
The `workload_registrations` table maps each SPIFFE URI — a **lookup key**,
never parsed for claims — to what it names:

- **`agent`** — a hypervisor-node agent, by name. The agent mTLS surfaces
  (`AgentMTLSAuthenticator.resolveAgent`) resolve the verified URI through
  the registry: a first-seen agent identity is validated against the
  trust-domain/path rules and then registered; a URI registered to a
  different principal is rejected even with a valid agent path.
- **`service_account`** — a workload authenticating as a `ServiceAccount`, a
  project-scoped resource (`serviceaccount:*` actions) that is also a Cedar
  principal. Its project role is an ordinary guardrail-checked binding
  (`PUT /api/service-accounts/{id}/project-role`).
- **`workload`** — a directly registered customer workload; the registration
  row itself is the principal (`principal_type = workload`). Registered by
  system administrators (`/api/workload-registrations`), granted per-project
  via `/api/projects/{id}/workload-grants/{registrationID}`. Since STR-55 a
  VM's **instance identity** is the same kind of row, written by the VM's own
  create transaction rather than by an operator: `vm_id` links it to the VM,
  `ON DELETE CASCADE` destroys it with the VM, and `organization_id` is the
  project's root organization. No `display_name` is stored — a VM-owned row's
  label is the VM's *current* name, hydrated at read time, because a stored copy
  would decay from the first rename and the registry listing is exactly where
  someone goes to ask which VM an identity belongs to.

The registry listing is paged and filterable (`kind`, `spiffeId`, `vmOwned`),
which it did not need to be while rows were only ever hand-registered. Both of
instance identity's remediation paths — the `409` a VM create answers when a
constraint could not be satisfied, and the backfill's stranded-VM warning — send
an operator to `GET /api/workload-registrations?spiffeId=…`, so an unbounded
listing of one row per VM would fail exactly where it is needed.

The registry is the platform's. An organization reads its own identities at
`GET /api/organizations/{id}/workload-identities`, which takes `iam:readPolicy`
on the organization: service accounts, VMs, sandboxes and directly registered
workloads with their roles, SPIFFE IDs and certificate state. A VM, sandbox or
service account the caller can't read is left out. A directly registered workload
is no node of the tree and has no read action, so the organization's policy readers
see every one registered for it. A role is listed without what it is on where the
caller lacks `iam:readPolicy`: outside the organization, or where a guardrail denies it.
Authored policies that name an identity count as access too, without their name when
the caller can't read them. Policies that name nobody are listed in `openPolicies`,
since any identity may match them, but only those the caller can read: one of another
organization that lets everyone in there is not reported.

A guest belongs to the organization its project is in now
(`WorkloadRegistration.currentOrganizationID`). The row's `organization_id` is from
when the guest was created, and a project transfer doesn't change it.

A workload that cannot be placed in an organization is **external to every
one**, so binding a role to it requires `iam:grantExternal`
(`CrossOrgBindingGate.isExternal`). That is a directly registered workload whose
`organization_id` is NULL, or a guest whose project resolves to no organization. The
second is only defensive: `Project.validate()` refuses a project belonging to neither
an organization nor a folder, and both project-create routes are nested under an
organization. A NULL on a guest's own row doesn't matter, since its project places it.

In the Cedar schema, `Workload` and `ServiceAccount` are principal types
alongside `User`: every role carries four `Grants` sets (users, groups,
service accounts, workloads) and role permits are `is`-guarded per principal
type. The membership-shaped platform policies (`platform-system-admin`,
`org-membership`) are `principal is User`-scoped — machine principals hold
only what bindings give them.

### JWT-SVIDs as programmatic credentials (issue #495)

Registered workloads present a **JWT-SVID** as a bearer token to authenticate
on the HTTP API — the request-path authentication of machine principals the
registry could describe but nothing could exercise. Unlike an X.509 SVID it
survives hops that cannot carry a client certificate (load balancers,
TLS-terminating ingress), which is what makes it usable from CI and
automation; that same bearer property is why its reach is narrow by
construction:

- **Verification** (`JWTSVIDVerification`, `JWTSVIDAuthorityStore`): the
  signature must chain to the trust domain's *current* JWT authorities, read
  from the SPIRE server's bundle API and cached for
  `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL`. There is no background refresh task:
  the cached set expires and the next request re-fetches it, and a token
  naming a `kid` we do not hold forces an immediate re-fetch (rate-limited),
  which is how key rotation is picked up without a restart. Concurrent
  fetches collapse onto one in-flight request, so a cold cache under load
  dials SPIRE once rather than once per request. Only asymmetric algorithms
  are accepted; an HMAC "signature" would be forgeable by anyone holding the
  public JWKS.
- **Audience**: the token must name this control plane (`SPIFFE_JWT_AUDIENCE`,
  default `spiffe://<trust-domain>/control-plane`). A token minted for another
  relying party is rejected even though its signature is good.
- **Identity, not authorization**: the verified `sub` is a lookup key into
  `workload_registrations` and nothing else. A valid SVID for an unregistered
  identity authenticates as **nobody** (401); a registered one becomes an
  ordinary Cedar principal whose access is whatever its role bindings say.
  No claim in the token grants anything.
- **Agents are refused**: an identity resolving to `kind = agent` cannot be
  used as an API credential (403). Agents authenticate the transport with
  mTLS and are not Cedar request principals; accepting a bearer token for one
  would create an API principal out of an identity minted on every hypervisor
  node.

The request path generalized with it: `Request.actingPrincipal` is the seam,
and `req.can` / `req.authorize` / `req.canFilter` and the default-deny
middleware all ask for it rather than for a `User`. The evaluator itself
needed no change — it has taken a typed `IAMPrincipal` since #491.

A handler that needs a user record refuses a workload credential with a 403
that names the reason, never a 401: the credential was accepted, and a client
that answers 401 by minting a fresh token would retry forever.
`AuthorizationMiddleware` enforces this for every route it classifies, by
translating a handler's 401 for a request that carries a verified JWT-SVID
(STR-410).

Two surfaces stay user-only by design: the **self-scoped identity plane**
(`/api/api-keys`, `/api/users/me`, `/api/oauth` — "my keys" has no referent for
a service account) and
**the platform's own surfaces** (`requirePlatformAction`), since system
administrator is a property of a user record. A machine principal's organization scope, for the collection-level
"are you anyone in this org" checks, comes from where it is — the
organization of a service account's or a guest's project, or the one a directly
registered workload was registered for — never from membership, which machine principals do not have.
Those collection-level checks are *membership probes*: see "A substituted
question does not carry the ceiling" above for why they do not carry a
credential's restriction.

**Reads today, mutations still user-only.** Listing and reading VMs and
sandboxes (and every handler that authorizes purely through the evaluator)
works for a machine principal. The async-mutation endpoints do not: they call
`requireActingUser`, and the operations façade falls back to "the initiator may
read it" once the resource row is gone. A machine principal has no user id to
put there, so those handlers refuse with a 403 naming the reason rather than
recording a misleading initiator.

The storage half of widening them already exists: `resource_events` (ADR 0001
stage 2) records every mutation against a principal-typed **actor** — type plus
id, with no id at all for the system actor — and since STR-152 it is the only
attribution record there is. What remains is threading the request principal
through the mutation endpoints instead of insisting on a user, and the matching
change to the façade's initiator fallback.

**Agent tools that run commands in sandboxes use a person's API key.** That is a
decision (STR-317), not a gap to work around: a service account can list and
read sandboxes but not run commands in them, and a sandbox's own identity
doesn't act on the Strato API. Running commands therefore always traces back to
a person, and stops when that person loses access. To keep a tool from doing
more than that, give it its own key, limited to the one action and the one
project it works in:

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

Add `sandbox:read` for a tool that lists sandboxes or reads recorded output, and
use `sandbox` with a sandbox id as the node to allow a single sandbox. The audit
events of every command name the key that ran it
([what commands leave behind](./sandboxes.md#what-commands-leave-behind)), so a
key per tool also tells the tools apart.

Off by default (`SPIFFE_JWT_SVID_AUTH_ENABLED`): it widens the credential
surface from mTLS-only to bearer tokens accepted, which is an operator's
decision. Requires `SPIRE_ENABLED` and `SPIRE_SERVER_API_ADDRESS`. Only
identities in the configured trust domain are accepted, because the control
plane holds only that domain's JWT authorities.

Still future: the impersonation flow (minting short-lived credentials as a
service account), which brings an action of its own when it ships.

### Guest identities (issue #496)

The registry describes SPIFFE identities Strato *authorizes*. A separate design
proposal — [guest-identity](./guest-identity.md) — covers issuing SVIDs to the
VMs and sandboxes Strato hosts, for their own service-to-service mTLS. The two
are deliberately independent, and the invariant above is why: an SVID minted for
a guest names a workload and grants nothing. Turning it into a principal is an
ordinary registration — the same `workload_registrations` row and the same role
bindings as any other machine principal.

**A VM is that principal today (STR-55).** Every VM is registered under
`spiffe://<trust-domain>/vm/<vm-id>` (the id lowercased) in its create
transaction, and the row is cascade-deleted with the VM. The trust domain is
the platform's, for every organization, and the URI never moves. The VM's
SPIFFE ID is published to the guest through the instance metadata service:
publishable precisely because it is a *name*. STR-57 now lets the hosting agent
obtain a short-lived bearer credential naming that same principal through a
placement-checked mTLS route. STR-62 bridges that route to the authenticated
`/strato/v1/identity` IMDS endpoint with local audience enforcement and a
per-VM, per-audience half-life cache. The invariant is unchanged: the token names
the VM and grants nothing; ordinary bindings still decide authorization. Guest minting
has its own explicit relying-party allowlist, `GUEST_IDENTITY_AUDIENCES`, so it
does not accidentally inherit the API's `SPIFFE_JWT_AUDIENCE` and turn every
guest into a bearer-token client of Strato.

**A sandbox is the same principal (STR-166)**, under
`spiffe://<trust-domain>/sandbox/<sandbox-id>`, registered in its create
transaction by the same trust-domain rule, cascade-deleted with it on
`workload_registrations.sandbox_id`, and unconditional for the reason below. A
database check keeps a row from naming both a VM and a sandbox. **A fork is a
create** (STR-173): it gets a registration of its own under its own id and none
of its source's grants.

**Certificates are separate, and opt-in** (STR-167). A VM or sandbox can be given
an X.509 certificate for its own service-to-service mTLS, under a second name in
its organization's trust domain. `PUT /api/vms/{id}/certificate-issuance` and its
sandbox twin turn it on, with `vm:update` or `sandbox:update`. The registration
records it in `certificate_issuance_enabled` and `certificate_spiffe_id`. Strato
accepts neither that name nor the certificate for anything: the platform-domain
name stays the only principal. See
[guest-identity](./guest-identity.md#certificates).

**Identity is not opt-in per VM, or per sandbox.** The issue that specified this work asked for
an opt-in switch, default off, on the reasoning that a VM with an identity lets
anything inside it act as that principal. That switch was deliberately not built,
because the invariant this section opens with already provides what it would: a
registration carries no grants, so until an operator writes a role binding
against the principal it authenticates and authorizes nothing. A per-VM switch
would be a second lock on a door the authorization model holds shut, and the
first thing to drift out of sync with the registry. The audited, explicit step is
the *binding*, which is where it belongs.

Two consequences worth stating plainly:

- With `SPIFFE_JWT_SVID_AUTH_ENABLED` on and guest SVID delivery shipped, any
  process in any guest could present its VM's identity to the API. Zero bindings
  means zero access, and the middleware is default-deny — but list endpoints
  accept any authenticated principal and then filter, so such a caller gets a
  `200` with an empty list rather than a `401`. That is the intended shape.
- `DELETE /api/workload-registrations/{id}` is the **only** revocation lever, and
  it is one-way: identity is granted at VM create and nothing re-creates the row.
  A self-heal would undo the only revocation lever on an unpredictable delay.

`/vm/` and `/sandbox/` are reserved by
`WorkloadRegistry.validateRegistrable`, alongside `/agent/`, so even a system
administrator cannot hand-register an identity that a guest lifecycle owns.
The minting path deliberately does not route through `validateRegistrable`: its
contract is validating a URI *supplied to a registration API*, while guest
identities are composed by the lifecycle that owns the reserved namespace. The
`spiffe_id` unique index remains a defense against legacy or directly inserted
rows; a collision is answered by the create path's retry redrawing the VM's id.

## Architecture: the evaluator is in-process

SpiceDB was a stateful network service; Cedar is a library. The migration
inverted the data flow:

- **Postgres is the only authorization store** (bindings, roles, guardrails,
  the resource tree). Consistent with the multi-replica model where Postgres
  is the sole source of truth.
- Each control-plane replica compiles the policy set once and holds it in
  memory. **The policy set is versioned**; the version appears in every
  decision log entry. Policy-store writes invalidate replicas via the existing
  Valkey nudge pattern, backstopped by periodic re-read. Bindings themselves
  are read per-request from Postgres, so grant/revoke needs no invalidation —
  a revoke is effective on the next request on every replica.

  **Versioning (shipped).** `iam_policy_set_versions` is an append-only log:
  every change to the platform policy, the guardrails, or the role store
  appends a row carrying a monotonic `version`, the reason, and who made it.
  For roles that means role CRUD (`/api/iam/roles`), the boot-time
  reconciliation of the seeded rows, and the org/project delete cascades that
  remove owned roles — each inside `withPolicySetChange`, each bumping only
  when something actually changed, so a rolling deploy of an unchanged
  registry is silent.
  Allocation is `max + 1` under a uniqueness constraint, so two replicas
  bumping concurrently get two versions rather than one lost update. Version
  and change commit in the same transaction — a change without its bump leaves
  every replica serving a stale policy set with nothing to tell them
  otherwise. `PolicySetVersionCache` holds each replica's view and is the seam
  the compiled set hangs off (#480); it refreshes on the `policy-set:version`
  broadcast (a broadcast, unlike the `replica:{id}:*` channels — a policy
  change concerns every replica) and on a 30s re-read that bounds how long a
  lost message can leave a replica stale. Role *bindings* deliberately bump
  nothing, per the paragraph above.
- **The entity-slice loader** is the security-critical component: one shared
  function that gathers, per check, the resource's ancestor chain, the
  principal's group memberships, the applicable bindings along the chain, and
  referenced attributes, and hands them to Cedar. Cedar only knows what it is
  given — a missing edge is an authorization bug. It gets the heaviest test
  investment in the system.
- The Swift↔Cedar binding wraps the `cedar-policy` crate's FFI module
  (JSON-in/JSON-out) from Rust; there is no official Swift binding.

### The Cedar encoding (shipped with #480)

The schema, the static policies, the loader, and the compiled-set cache are in
`Sources/App/IAM/Cedar/`. The choices that matter:

- **The schema is generated from the role registry** (`CedarSchemaBuilder`),
  never hand-maintained: entity types (one per `IAMNodeType`, with the OU →
  `Folder` rename already in the Cedar vocabulary), the per-operation action
  inventory, and the condition vocabulary as the request `Context` (`mfa`,
  `sourceIP`; `expires_at` is enforced when bindings are read, and
  `environment` matches the resource). The `Context` shape is declared;
  `credentialRestricted` is the one request-side attribute wired so far
  (STR-115), and the ambient condition half (`mfa`, `sourceIP`) is still
  unpopulated, which is why binding conditions are unimplemented (STR-108) — a
  role's or guardrail's own `when` clause is what carries a condition today.
- **Roles are nested action groups, lower-inside-higher**: `vm:read` is a
  member of `role:viewer`, and `role:viewer` of `role:operator`, up the chain
  — so `action in Action::"role:admin"` transitively reaches everything while
  `role:viewer` reaches only the viewer set. The direction is the easy thing
  to get backwards; `CedarSchemaTests` proves every action's group closure
  equals `IAMRoleRegistry.roles(granting:)`, which over a finite inventory is
  the subsumption check in full.
- **Per-service action groups** (`svc:vm`, …) are the compilation target for
  `service:*` guardrail patterns, so a service ceiling covers actions shipped
  after it was written.
- **Bindings enter as request data, not policies.** The entity-slice loader
  (`EntitySliceLoader`) flattens the principal's active, unconditioned
  bindings along the ancestor chain into `context.grants` (per-role user and
  group sets); the static role policies test membership in those sets. This is
  what keeps grant/revoke free of cache invalidation. Conditioned bindings are
  skipped and counted, never flattened — flattening one would widen it. Since
  STR-108 the schema refuses to store one, so the count stays zero and the skip
  is defence in depth against a row written against an older schema.
- **Guardrails compile to `forbid` policies** (`GuardrailRendering`), one
  per row, id `guardrail-<row id>` so a denial names its ceiling. The attach
  node becomes `resource in <node>` over the chain's parent edges;
  `external_to_organization` compiles against the attach node's resolved org.
  The compiler can emit forbids and nothing else. `GuardrailRendering` owns
  *every* rendering of a guardrail row — this compiled forbid, the write-time
  check's solver-facing permit, and the structural match the store and
  who-can use — as projections of one parsed representation, so the three
  cannot drift.
- **`CedarPolicySetCache`** holds the per-replica compiled set, reconciled on
  every `PolicySetVersionCache` refresh — the Valkey broadcast and the 30s
  re-read both funnel through it, so the cache adds no invalidation machinery.
  The hook is **level-triggered** (rebuild whenever the cached set's version
  differs from the observed one, an integer comparison when in sync): the
  version cache advances before listeners run, so an edge-triggered listener
  whose rebuild failed would wait for the *next* policy write. A failed
  rebuild keeps the previous set — stale converges within one tick, empty
  would deny everything or drop ceilings.
- **The engine itself sits behind `CedarEngine`.** Since #481 the engine is
  real: [samcat116/swift-cedar](https://github.com/samcat116/swift-cedar)
  wraps the `cedar-policy` crate via UniFFI and ships prebuilt binaries for
  Linux and Apple, so `SwiftCedarEngine` parses and strictly validates the
  schema and policy set at compile time (a set that fails validation keeps the
  previous one, per the cache's stale-beats-broken rule) and evaluates checks
  through the formally verified evaluator. Policies are parsed individually
  with their assembler-assigned ids (`role-editor`, `guardrail-<id>`, …) —
  Cedar's set parser would assign positional ids and decisions could never
  name what decided. The (role × action) enumeration that was verified against
  the crate out-of-band in migration phase 3 now runs in-repo through the
  actual engine (`SwiftCedarEngineTests`).

### Required APIs (day one of the new system, not v2)

1. **`can-i`** — hypothetical checks, `POST /api/authorization/check`. **Shipped.**
2. **`who-can`** — the reverse index, `POST /api/authorization/who-can`. **Shipped.**
3. **Policy simulator** — evaluate a proposed change against recorded
   historical decisions before applying.
4. **Decision logs** — every authz decision with the reason, the policy
   version, and the tier that produced it. Distinct from the mutation audit
   log; this is what makes guardrail denials debuggable. **Shipped** (#481) —
   see "Decision logs" below.

`who-can` *enumerates* from `role_bindings` plus the resource tree — an
ancestor walk (`IAMResourceTree`) and a group expansion — because a reverse
query against an evaluator means enumerating every principal and checking
each; against tables we own it is a bounded set of indexed reads. This is what
the one-parent invariant buys. What each enumerated candidate can *actually
do* is then decided by `IAMDecisionEngine` — the single evaluator shared with
enforcement — so the tables explain grants while the engine has the last word
(the `ceilinged` marks, and every `WhoCanService.can` verdict).

Because not every grant is a binding, each answer carries the reason it was
included — `binding` (with the role, the node it was granted on, and the group
it was inherited through), `orgMembership` (the two membership-derived
actions), or `systemAdmin`. A principal appears once per distinct grant, since
revoking access means revoking all of them. Principals from other orgs are
reported, not filtered: cross-org access is exactly what most needs to be
visible.

Reading who holds access is itself administrative — both endpoints require
admin over the resource or a container above it.

Both forms of `can-i` answer from the evaluator — exactly what gates
requests, guardrails included, with no admin fast path (a forbid can deny an
admin, so short-circuiting to "true" could lie). The caller-scoped form is
the enforcement path itself (`req.can`, which records a decision-log row) and
accepts only a canonical registry action and IAM node. Unknown actions and
actions that do not apply to the submitted node type are rejected before
evaluation.
The arbitrary-principal form (`WhoCanService.can`) decides through
`IAMDecisionEngine` without recording, plus the reachability gates a real
request would have hit first: a disabled or nonexistent principal answers
`false`, and a *group* — a binding subject that never makes a request —
answers from its bindings minus the matcher guardrails that can name one.

### Decision logs (shipped with #481)

**Cedar gates requests inline** — `IAMDecisionEngine` decides (the one
evaluator, shared with `who-can`), `IAMAuthorizer` enforces and records — and
every decision lands in `iam_decision_logs` with the deciding policy ids, the
policy-set version, and the tier. Each row stores the canonical `action`,
`node_type`, `node_id`, and authoritative `decision` directly. STR-228 removed
the translation and shadow-comparison fields left by the migration
([ADR 0004](../adr/0004-cedar-for-authorization.md) records that history). The
pieces that matter:

- **Coverage is total by construction.** Every check `IAMAuthorizer`
  evaluates — the middleware's route-mapped checks and canonical `req.can`
  calls — is recorded off the request path, queued for a batching
  drain.
  `IAM_DECISION_LOG_ENABLED` controls whether rows are written at all; it
  defaults on everywhere except `.testing`, where hundreds of unrelated
  controller tests would each pay a background insert per check for rows
  nothing reads (the IAM suites that assert on rows opt in).
- **The authorization question is canonical at the edge.** Route metadata,
  middleware, handlers, list filters, and the public check API all pass a
  registry action and typed IAM node. Middleware validates that the action is
  registered and schema-applicable before entering a guarded handler.
- **Decision rows record why, not just what**: the determining policy ids
  (which is why the engine compiles policies under their assembler ids), the
  derived tier (`platform` / `guardrail` / `credential` / `grant` /
  `default-deny`), the credential the request arrived on, the
  policy-set version, the containing org, and the count of conditioned
  bindings the slice deliberately skipped. Cedar-side failures are verdicts of
  their own (`skipped`, `error`) — a replica that never compiled its set shows
  up as a wall of `skipped` rows, not silence.
- **`GET /api/iam/decision-logs`** (`platform:readDecisions`) and `/summary`, which
  buckets decisions by canonical action, verdict, and tier over a bounded
  window (`?sinceHours`, default 24 — the log takes a row per check, so an
  unbounded `GROUP BY` would scan the whole retention window), are how the
  log is read. During the migration's rollback window this is where the
  mismatch burn-down ran
  ([ADR 0004](../adr/0004-cedar-for-authorization.md)).
- Rows are append-only, FK-free (decisions outlive what they describe), and
  pruned by a retention sweep (`IAM_DECISION_LOG_RETENTION_DAYS`, default 30,
  cluster-singleton via the coordination sweep lock). The sweep is armed even
  when recording is switched off, so the kill switch stops new rows without
  stranding the ones already written.
- **Recording is bounded, not free.** Recording is off the request path but
  not off the connection pool: a row still costs a connection, against a
  Fluent pool that is bounded per event loop (`DATABASE_POOL_SIZE` divided
  across the loops; the driver's own default was one each). It used to cost
  one background task and one single-row insert *per check*, so a VM create —
  three authorizations — spawned three inserts competing with the create's own
  queries; the wait for a connection, up to ~530ms on a loaded host, is what
  the traces showed (#736). Decisions now go through `IAMDecisionQueue`: a
  bounded buffer (`IAM_DECISION_LOG_MAX_QUEUE_DEPTH`, default 2048) drained by
  a single task that writes each batch (`IAM_DECISION_LOG_MAX_BATCH_SIZE`,
  default 128) as one multi-row insert. Recording therefore holds at most one
  connection at a time, and the batching is self-regulating: an idle drain
  writes each row as it arrives, a drain waiting on a connection accumulates,
  so rows coalesce exactly when the pool is contended. Overflow is shed and counted
  rather than queued without limit, so a saturated queue is a number rather
  than a latency regression in the request path. The drain runs with no
  service context: it outlives the request that started it and carries other
  requests' rows, so its inserts form their own trace instead of nesting under
  one arbitrary `iam.authorize` span. Shutdown flushes the queue before
  Fluent's pools close.

Since cutover the system-admin bypass is gone from the middleware and
`req.can`: admins are allowed by the `platform-system-admin` policy inside the
evaluator, so their decisions appear in the log (`AuditMiddleware` derives its
admin-bypass marker from the determining policy ids) and tier-2 guardrail
forbids bind them like everyone else. The controller-local admin
*object-check* skips that briefly survived the cutover are gone too, so every
per-object decision — admin or not — flows through the evaluator, and the
middleware's handler-evaluated assertion covers all users. What legitimately
remains admin-conditional in controllers:

The query-level list widenings that survived cutover — the "list twins" of
`platform-system-admin`, where a list endpoint skipped per-row checks for
admins — are gone as well. They returned the same rows the evaluator would
have allowed, but they returned them *without asking*: no decision-log row,
and, more seriously, no tier-2 guardrail. A guardrail forbidding `site:view`
in an organization bound an admin on `GET /api/sites/:id` and not on
`GET /api/sites`. Every list endpoint now filters per row through `req.can`
for every caller, admins included.

The pre-cutover audit ([ADR 0004](../adr/0004-cedar-for-authorization.md))
looked for handler-level *allows* that bypassed the evaluator, so it could
not see the other shape of the same gap: a list that never asked at all. The
container lists — projects, folders, quotas, and the
hierarchy tree, search and resource dumps under `/api/organizations/:id` —
gated on `view_organization` and then returned everything inside the
organization, which is exactly the `inherited_member` behaviour the invariant
above deliberately reverses: bare membership let you enumerate every project
name, description, folder and VM count in the org while every individual
`GET /api/projects/:id` answered 403 (issue #870). They route through the
evaluator now — projects and quota rows in STR-116, folders, the hierarchy
tree, its resource dumps and both search routes in STR-113 — on
`project:read` / `folder:read` / `vm:read` / the quota's own scope.
**Reaching a container is not reaching its contents**: an organization-level
gate says the caller may see the container, and each row inside it is still a
decision of its own. `docs/architecture/authorization-edge-audit.md` carries
the per-endpoint table and what remains open.

Two things the fix has to keep apart, because collapsing them is how the leak
happened: the query **bound** and the **gate**. A bound derived from
membership rows decides too — silently, by never putting a row in front of the
evaluator — which is the same defect pointing the other way, and it costs a
caller rows they hold a real grant on. So a bound has to come from the
caller's grants (`ProjectVisibility`) wherever the gate can see further than
membership does.

What legitimately remains outside the evaluator in controllers, in exactly two
shapes:

- **Rows scoped to their initiator**: `GET /api/operations/:id` after the
  underlying resource is deleted, and `/api/api-keys`. Row scoping, declared
  with `req.markRowScopedAuthorization()`.

- **The list-scoping narrowing** in `ProjectVisibility` (issue #688). The
  project-scoped list endpoints (`/api/volumes`, `/api/networks`,
  `/api/security-groups`, `/api/floating-ips`, `/api/dns-zones`, and since
  issue #870 the project-scoped rows of `/api/quotas`) used to load every
  project in the installation and evaluate each one; they now derive a *superset* of the
  caller's reachable projects from their own grants and narrow the row query to
  it, then decide each project the surviving rows land in through `req.can` as
  before. An admin holds no bindings, so a bindings-derived superset would be
  empty and would hide rows the evaluator allows — hence the one
  `isSystemAdmin` read, which skips the narrowing entirely. It can only widen
  what reaches the evaluator, never what the evaluator allows, so a guardrail
  forbidding `project:read` narrows an admin's list exactly as it does anyone
  else's.

Nothing else decides access from `User.isSystemAdmin`. The two business-rule exemptions that
used to — an agent hosting another tenant's workloads, and explicit
agent-artifact overrides — are policy now (see below), and the identity plane
is an ordinary resource type.

### The identity plane is a resource type

A user record is `IAMNodeType.user`, a Cedar resource as well as a principal.
`UserController` used to spell its rule as
`currentUser.isSystemAdmin || currentUser.id == userID` — a decision the
evaluator never saw. Both halves are tier-1 policies now:

- `platform-user-self` — `permit (principal is User, action in [user:read,
  user:update, user:delete], resource is User) when { principal == resource }`.
- `platform-system-admin` covers anyone else's record, as it does everywhere.

Consequences worth knowing:

- A user node is **parentless**. Users belong to organizations as a set
  (`memberOfOrgs` on the principal entity), which the tree's one-parent
  invariant cannot express, so nothing inherits down to a user record and
  `IAMResourceTree.ancestors` returns a one-element chain that counts as
  complete. `iam:*` actions exclude `User` for the same reason: a binding or
  guardrail attached to a user record could never grant or deny anything.
- **Known gap:** guardrails therefore cannot ceiling `user:*`. A guardrail
  attaches to a node and compiles to `resource in <node>`, and nothing is ever
  `in` a user record, so an org-scoped forbid on `user:delete` does not fire.
  Pinned by `AdminExceptionPathTests` so the gap stays a decision on record.
  Closing it means giving users a place in the tree, which multi-org
  membership rules out today; the alternative is a guardrail shape whose
  resource side is a type rather than a container.
- `GET /api/users` filters per row on `user:read` like every other list
  endpoint, so a non-admin gets a 200 listing themselves rather than a 403.
- `POST /api/users` (invite) is `platform:inviteUser` on the platform node: the
  record does not exist yet and a user has no container to check instead.
- In the entity slice a self-check merges principal and resource into one
  entity. Two entries under one UID would shadow `systemAdmin` and
  `memberOfOrgs` and silently break both tier-1 policies. Conversely, a user
  standing as the resource must carry those required attributes too, or the
  whole entity store fails schema validation and the check fails closed.

### The deployment is a resource type

Some surfaces belong to the installation and to no organization. They used to
read `isSystemAdmin` in the controller, which wrote no decision row and gave a
credential restriction nothing to intersect with. They are ordinary decisions
now (STR-410), on `IAMNode.platform`: a parentless singleton (`Platform` in
Cedar) with no table behind it.

| Action | Surface |
| -- | -- |
| `platform:readAuditEvents` | `GET /api/audit-events` |
| `platform:readDecisions` | `GET /api/iam/decision-logs`, its `/summary`, and `GET /api/iam/policy-set/version` |
| `platform:readHierarchy`, `platform:repairHierarchy` | `/api/hierarchy/validate`, `/api/hierarchy/repair` |
| `platform:readOrganizations` | `GET /api/organizations/all` |
| `platform:inviteUser` | `POST /api/users` |
| `platform:readWorkloadIdentities`, `platform:manageWorkloadIdentities` | `/api/workload-registrations`, `GET /api/workload-identity`, `GET /api/workload-identity/hosts` |
| `platform:manageFloatingIPPools` | changing a floating IP pool that has no organization |
| `platform:manageInboundDNS` | `PUT /api/dns-zones/{id}/inbound` |

Handlers ask through `req.requirePlatformAction(_:)`.

**A row with no organization is decided here too, on its own action**:
`agent:*` for an agent or enrollment from before scoping, `quota:read` and
`quota:manage` for a quota with no scope, `floatingip:read` and
`floatingip:list` for a pool, and `operation:read` for an operation whose
resource is gone. The list and the item route therefore give one answer.

Only the tier-1 `platform-system-admin` policy permits anything on this node,
and that is structural:

- Nothing can be bound, attached, or scoped to it. A request that names
  `platform` as a node type is refused, and an authored policy that pins it is
  outside every owner's subtree.
- A role, guardrail or authored policy that lists a `platform:*` action is
  refused, and the action catalog leaves them out. A role grants on its node and beneath, and a
  guardrail forbids there; the platform is beneath nothing. As with `user:*`,
  **guardrails cannot ceiling these**. A credential restriction can.

### Agent restrictions as policy

Two agent rules used to live in `AgentController` as admin-only escalations.
Both are policy now, so they show up in the decision log and a custom role or
guardrail can move them:

- **`platform-agent-foreign-workloads`** — a `forbid` on `agent:manage` when
  the agent hosts a VM, sandbox, or volume belonging to another organization
  and the principal is not a system admin. This replaces
  `requireNoForeignWorkloads`. Until placement is org-scoped (phase 2 of the
  hierarchy overhaul), a delegated org admin must not force-offline,
  deregister, or restart an agent carrying another tenant's workloads. Being a
  `forbid`, it beats every `permit` — `platform-system-admin` included, which
  is why it exempts system admins explicitly. Service accounts and workloads are
  never exempt.

  `Agent.hostsForeignWorkloads` costs a workload inventory, so the entity-slice
  loader fills the attribute in only for the actions
  `IAMRoleRegistry.agentForeignWorkloadGuardedActions` names — the same
  constant the policy's action list is built from, so the two cannot drift into
  a silently detached ceiling. The attribute is optional and the forbid guards
  its read with `has`, so fleet listing never pays for it. This is the only
  place an action reaches the slice loader.

  **Tradeoff:** the controller version returned a specific reason ("Agent hosts
  VMs belonging to another organization…"). A policy denial is a generic 403,
  so an org admin refused here has no inline explanation. The decision log
  names `platform-agent-foreign-workloads` as the determining policy, which is
  where to look — worth surfacing in the UI if operators trip over it.
- **`agent:updateArtifact`** — a distinct action for overriding an agent
  update's artifact URL. That binary is installed and run as the agent on the
  hypervisor host, which is a strictly larger power than `agent:manage`, so it
  gets its own name rather than riding along inside it. No seeded role carries
  it (`IAMRoleRegistry.systemAdminOnlyActions`), leaving `platform-system-admin`
  as the only thing that grants it today.
- **`agent:renewCredentials`** — a distinct action for giving a registered node
  a new SPIRE identity (STR-424), for the same reason. Whoever redeems the
  result can act as the node and read the configuration of every workload placed
  on it. Placement ignores folders, so those workloads can belong to projects
  that a folder admin with `agent:manage` has no access to. The
  foreign-workloads forbid covers it too.
- **`network:announce`** — a distinct action for announcing a network's private
  subnets outside its site (STR-448). The outside has one routing table for all
  projects, so the first to announce a range keeps the others from it. Whoever
  creates a network administers it, so `network:update` would let any project claim
  a range. `PUT /api/networks/{id}/announcement` checks it on the network.

### Enforcement path (shipped with #482)

Authorization is **structurally default-deny** at `AuthorizationMiddleware`:
every registered route must fall into exactly one class — **public** (the
explicit allowlist: login, health, the agent mTLS surfaces, the SCIM data
plane), **loginOnly** (identity-plane surfaces whose authorization is row
scoping by construction: API keys, users, operations, OAuth sessions, the
can-i/who-can endpoints), **resource-mapped** (`/api/vms`, `/api/sandboxes` —
the middleware itself evaluates the method/path-derived check), or
**handlerChecked** (authorized in the handler through the evaluator). A path
matching no class is denied, and `assertAllRoutesClassified` fails *boot* if
a route is registered without one, in every environment — adding an endpoint
forces a classification decision, and the whole test suite enforces it.

For handler-checked routes the middleware also asserts, after the handler
runs, that a successful request actually evaluated a decision (`req.can`, the
evaluator, or an explicit `req.markRowScopedAuthorization()` /
`req.markUndecidedRead()` declaration) — a hard 500 under `.testing`, an error
log in production. Reads are asserted like
mutations (STR-410). An empty `canFilter` batch counts as decided, so a list
that matched no rows is not mistaken for a forgotten check;
`markUndecidedRead()` is only for reference data that describes the software.

The system-admin bypass is re-expressed as the `platform-system-admin` tier-1
policy, so it flows through the evaluator and appears in decision logs
instead of skipping authorization entirely — which also means guardrail
forbids bind system admins. The deployment's own surfaces are decided the same
way, on the platform node, so every admin allow leaves a decision row.

Two enforcement details worth naming:

- **A truncated ancestor chain fails closed.** A chain that does not reach an
  organization (an orphaned intermediate node, a scopeless legacy site)
  under-grants harmlessly for tier 3, but is fail-*open* for tier-2
  guardrails: a `forbid (… resource in Organization::"X")` silently stops
  matching below the break while an in-chain binding still permits. The
  evaluator denies such checks outright, loudly, before evaluation — system
  admins included; repair goes through the hierarchy validate/repair surface,
  which is decided on the platform node. The three rootless-by-design shapes
  (an organization, a user record, and the platform) evaluate normally.
- **Unmatched paths return 403, not 404**: a request outside every route
  class is denied by the middleware before Vapor's router can 404 it. A
  deliberate default-deny consequence (and mild enumeration hardening).
- **A VM or sandbox named in a request *body* answers 404 for both "absent"
  and "forbidden"** (issue #881, STR-410). The subject of a route (`/api/vms/{id}`) keeps
  the ordinary split — the caller was handed that id, and a `403` there tells
  them nothing the route did not. But an id a caller may put in *any* body —
  volume attach, security-group attach *and detach*, and floating-IP attach
  all take a `vmId` — is sweepable, and the lookup necessarily precedes the
  check, so `404` vs `403` would be an existence oracle over another project's
  VMs. Those four sites go through `Request.reachableVM(_:action:)`, and the
  `sandboxId` that security-group attach and detach also accept goes through
  its twin, `Request.reachableSandbox(_:action:)`; the
  same reasoning already governs `LogicalNetworkService.resolveForWorkloadCreate`
  and VM create's `securityGroupIds`, which scope the lookup to the caller's
  project and report plain not-found. The cost is that a caller who can *see*
  a VM but lacks `update` on it reads `404` from those endpoints; the deny is
  still an ordinary evaluator decision, so the decision log keeps the
  distinction for operators. Refusals *behind* the check may still be specific
  — see the ordering rule in `ProjectContainment`. Pinned by
  `VMAttachTargetDisclosureTests`.
- **A project named in a create body is checked for existence *after* the
  permission check** (issue #1049). All seven project-scoped creates — VM,
  sandbox, volume, network, security group, floating IP, DNS zone — resolve
  their target project through `Request.authorizedProjectForCreate`, which
  authorizes first and confirms the row second, so `400 "Project {id} does not
  exist"` cannot be told apart from `403` by a caller sweeping ids. In practice
  that `400` is unreachable from the API: a missing project's chain never
  reaches an organization, so the truncated-chain rule above denies the check
  outright and every one of the seven answers `403` — for a system admin, and
  for a principal holding a binding pinned directly at the missing id. The
  assertion stays as the backstop against inserting against a dangling foreign
  key. Pinned by `ProjectResolutionTests`.
  - **VM and sandbox only joined this list with issue #1059**, and that is the
    security-relevant half of the change. `resolveProjectForCreate` used to look
    the project up *first* — `400 "Project not found"` — then check the caller's
    current organization (`403 "Access denied to project"`), and ask the
    evaluator last. The two answers were distinguishable, so `POST /api/vms` and
    `POST /api/sandboxes` were an existence oracle over other tenants' projects,
    at exactly the endpoints this bullet was written to exclude. They are built
    on `authorizedProjectForCreate` now rather than sitting beside it, so the
    ordering cannot diverge again. The current-organization check survives,
    moved *behind* the permission check: it still narrows VM and sandbox creates
    to the caller's current organization — the five infrastructure creates leave
    that entirely to the evaluator — but its `403` now only reaches a caller the
    evaluator already allowed, so it discloses nothing. Expect an *allow* in the
    decision log immediately followed by a `403` in that case.
- **No create infers a project** (issue #1059). Naming none is `400
  "projectId is required — name the project to <verb> <kind> in."`, at all
  seven. Two of them used to guess — VM and sandbox took the project *named*
  "Default Project", the other five took the organization's oldest — so the same
  empty body landed in different projects depending on the endpoint. Neither
  guess was a decision anyone made, and both were blind to projects living under
  a folder. Nothing named "Default Project" is privileged any more; an
  organization is still provisioned with a first project by that name, but it is
  a label no query reads. Same shape as networks losing their implicit fallback
  in issue #765.

#### The request-scoped cache (shipped with #686, extended by #735)

A check reads three things from the database: the principal's group and
organization memberships, the ancestor chain above the resource, and the
bindings along that chain. The first two are the same for every check in a
request, and the resource-mapped routes ask the *same question twice* on
purpose — the middleware evaluates the path-derived check and the handler
re-checks the same triple through `Request.authorizedVM` as defense in depth.
Before #686 that cost two entity slices, two evaluations and two decision-log
rows to answer one question.

`IAMRequestCache` (`req.iamCache`) memoizes, for the life of one request:
the per-user facts (`IAMUserFacts`: system-admin flag, group ids, org ids,
seeded with the `User` the session already authenticated), the resolved
ancestor chain per node, the principal's bindings at each chain node, and the
verdict per `(principal, action, node)`. A memoized verdict still sets the
audit flags — a consulted decision is one the request acted on — but is not
counted as a second decision or logged again; its span carries `iam.cache_hit`
so the double-check stays visible in a trace.

The bindings memo (#735) is what carries the saving across a request's
*distinct* questions, which the verdict memo can never help with. A VM create
asks three different questions — `org:read` on the organization, `image:read`
on the image, `vm:create` on the project — whose chains all pass through the
same org and mostly the same project, and each check used to re-read
`role_bindings` for those shared nodes. Bindings are role-shaped and
action-free, so one `(principal, node)` entry serves every check whose chain
passes through the node (cached as value snapshots, `IAMBindingFact`, not
model rows); only pairs no check has seen yet reach the query, and a later
check whose chain is fully covered — the create's third — loads its slice
without touching the database at all.

Staleness is not a hazard here: a mutation landing mid-request cannot make a
decision already made wrong, because the request was authorized against the
state it read. Nothing is cached beyond the request, so grant and revoke stay
free of invalidation machinery.

Two related shapes fall out of the same pass. The ancestor walk now returns
the leaf row's IAM-relevant attributes (`IAMLeafFacts`: `environment`, and a
network's project/site nullity) instead of discarding the row and re-reading
it for each attribute — one read of the leaf per check, and one place that
knows which resource types carry an environment. And a folder chain resolves
in at most two queries rather than one per level: the materialized
`organizational_units.path` prefetches the rows the walk is about to need,
while the parent pointers stay authoritative, so a stale path costs a query,
never a wrong chain.

#### Batch decisions (shipped with #687)

The cache above makes a *repeated* question free, but a list endpoint asks a
different question per row — `GET /api/vms` asks "may I read this VM?" once per
VM — so a hundred rows meant a hundred full evaluations and a hundred
decision-log inserts.

`IAMDecisionEngine.decide(_ targets:action:built:cache:on:)` decides a whole
batch of `(principal, node)` questions at once, and `Request.canFilter(_:on:)`
is the list-scoping sugar over it: hand it the page's nodes, get back the
subset the caller may act on. Cedar evaluation itself never needed batching —
it is pure CPU over an entity store already in memory — so all of the work is
in `EntitySliceLoader`, where every read became set-based:

- Ancestor chains resolve in one **lockstep walk**: each level of the tree is
  one query per node type in the frontier, for the whole batch at once.
  `IAMResourceTree.resolve(_ nodes:)` is now the only walk, and the
  single-node form is a batch of one — there is no second chain builder to
  drift from it.
- Principal memberships load in three queries however many principals the
  batch names (which is what makes who-can's ceiling marking, N principals on
  one node, cost what one principal costs).
- Bindings along every chain come back in **at most one query** (none when
  the request cache already holds every `(principal, node)` pair, #735), its
  predicate grouped as `(type, id-set)` pairs so a hundred-VM page is a
  handful of OR terms rather than a hundred.

The number of queries therefore depends on the *shape* of a batch — tree depth
and node types — not its size: scoping twenty-five VMs costs exactly what
scoping one costs, which `IAMBatchDecisionTests` asserts by counting queries
rather than by timing an endpoint.

Decision rows are batched to match: a batched authorization enqueues one
gated background task that writes the whole page as one multi-row insert.
Spawning a row per item is what used to push a large list into the recording
gate's shed ceiling — a hundred tasks each queueing for one of four slots.

The single-question forms (`decide(principal:action:node:)`,
`EntitySliceLoader.load(principal:node:)`, `IAMAuthorizer.authorize(…node:)`)
are all batches of one. Agreement between a batched list decision and the
per-object check it links to is therefore structural rather than a property
two code paths have to maintain — and it is pinned by tests over a mixed grid
of principals, actions, and node types all the same.

## Explicitly rejected

| Anti-pattern | Where it comes from |
|---|---|
| Primitive roles that auto-absorb all new permissions | GCP basic roles |
| A separate policy language for org-level ceilings | AWS SCPs |
| Silent `AccessDenied` with no indication a ceiling caused it | AWS |
| A bypass control plane that skips the evaluator | Azure storage keys, AWS root; our former system-admin bypass |
| Roles or claims carried in identity tokens / SVIDs | — |
| Additive-only evaluation with deny bolted on later | GCP; our former SpiceDB schema |
| Nested projects; multi-parent resources | — |
| Free-form customer-authored Cedar | — |
| Silent eventual consistency on grant/revoke | — |

### Deliberate guest-configuration grants (STR-92)

`vm:configureGuest` permits replacement of root-level guest intent and reading
its raw file contents through `/api/vms/:vmID/guest-config`. No seeded role
carries it. A custom role must grant it deliberately on the VM or its hierarchy;
`vm:*` guardrails still cover it. Read-only credentials cannot use this action,
including on the GET route. Updating also requires `vm:read` because the response
contains the VM. Ordinary VM details contain no raw guest file contents.
Idempotent replay rechecks this grant before returning a cached outcome.

### Account identity validation

Account creation and edits share the username, email, and display-name grammars.
Request DTOs normalize values before checking uniqueness; Fluent user middleware
also validates every new account and each changed identity field. Unchanged
legacy identity values do not prevent security-state changes such as disabling
an account or invalidating sessions. SQL length checks use Unicode scalar counts,
matching PostgreSQL `char_length`; the additive upgrade refuses incompatible
existing rows and requires explicit repair rather than rewriting identifiers.

OIDC derives email-shaped username claims from their local part and rejects
claims that cannot satisfy the username grammar. Without an email claim it uses
a provider/subject digest for a unique reserved `@identity.invalid` address and,
when no username claim is available, a bounded username. Synthetic addresses
never participate in verified-email linking. SCIM validates both creation and
replacement and returns protocol `invalidValue` errors for malformed input.
The headless bootstrap email defaults to `bootstrap@localhost.invalid`, and
explicit bootstrap identifiers follow the same grammar.
