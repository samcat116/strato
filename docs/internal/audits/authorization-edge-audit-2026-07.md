# Authorization Edge Audit (July 2026)

> **Status**: point-in-time record of the STR-116 enforcement-edge pass; its
> fixes landed in July 2026. "Open findings" records what has been fixed since and
> is not otherwise maintained — current invariants live in [iam](../../architecture/iam.md).

The Cedar evaluator answers correctly. Every authorization defect found during
IAM E2E testing lived in the layer *around* it — the HTTP boundary asking the
policy engine the wrong question, or not asking it at all. This document is the
systematic pass the point findings (STR-107, STR-113, STR-115) asked for: it
maps every gate to the action it resolves to and every list endpoint to its
per-row mechanism, so the edge is checkable against
[`iam.md`](../../architecture/iam.md)'s invariants rather than trusted to prose.

It is a companion to `iam.md`, not a replacement: `iam.md` documents how the
engine decides; this documents whether the edge asks it the right thing.

The executable guards derived from this audit:

- **Canonical route actions** — every guarded route names a registry action
  and IAM node directly. Middleware and privilege-tier tests pin those actions
  to their intended role sets. STR-228 removed the legacy translation table
  and its translation-specific tests.
- **Every authorization denial is attributable** — credential refusals write a
  `credential_restricted` row to `iam_decision_logs`
  (`APIKeyAuthenticatorTests.testScopeDenialRecorded`); previously they were the
  one denial class that left no decision row. Since STR-115 almost all of them
  are ordinary Cedar denies instead, and this row covers only the routes that
  authorize by row scoping rather than by deciding.

---

## 1. Gate → action → roles (the legacy vocabulary)

This table records the vocabulary that existed when the STR-116 audit ran.
STR-228 later converted every call site to the action in the "Resolves to"
column and deleted `IAMActionTranslation`. "Roles" is
`IAMRoleRegistry.roles(granting:)` for the resolved action — the set a binding
must name to pass the gate.

| Legacy permission | Resolves to | Roles that hold it | Intended tier | Verdict |
| -- | -- | -- | -- | -- |
| `view_organization` / `view_project` / `view_ou` / `view` / `read` | `<svc>:read` | viewer+ | read | OK |
| `download` | `image:download` | viewer+ | read | OK |
| `list` | `<svc>:list` | viewer+ | read | retired where no call site asked it (STR-410); `floatingip:list` and `serviceaccount:list` remain |
| `start` `stop` `restart` `pause` `resume` | `<svc>:<verb>` | operator+ | lifecycle | OK |
| `exec` (sandbox) | `sandbox:exec` | operator+ | lifecycle | OK |
| `create` `update` `delete` (resources) | `<svc>:<verb>` | editor+ | mutation | OK |
| `create_volume` / `_network` / `_floating_ip` / `_security_group` / `_dns_zone` | `<svc>:create` | editor+ | mutation | OK |
| `create_resources` | `vm:create` / `sandbox:create` (by path) | editor+ | mutation | OK |
| `snapshot` `restore` `clone` `resize` `attach` `detach` `export` | `<svc>:<verb>` | editor+ | mutation | OK |
| `view_console` | `vm:viewConsole` | editor+ | mutation | OK |
| `update_project` | `project:update` | editor+ | metadata edit | OK |
| **`manage_project`** | **`project:update`** | **editor+** | **admin (per call sites)** | **STR-107 — gate defect** |
| `manage_members` / `manage_organization` | `org:update` | admin | admin | OK |
| `manage_ou` | `folder:update` | admin | admin | OK |
| `manage` (site / agent) | `site:manage` / `agent:manage` | admin | admin | OK |
| `manage_agents` | `agent:manage` | admin | admin | OK |
| `exec` (vm) / `run` (vm) | `vm:exec` / `vm:runCommand` | none (custom role only) | root-on-VM | OK (issue #804) |

### The one wrong-privilege gate (STR-107)

`manage_project` translates to `project:update`, an **editor** action, but
`OrganizationAccessService.requireProjectAdmin` used it as the gate on
admin-only project surfaces — member/group role bindings, quotas, registry pull
secrets, project deletion and transfer. A project editor therefore passed an
admin gate and could self-promote to admin. The translation is not wrong
(updating a project's metadata *is* an editor act); the *gate* was asking an
editor question on an admin surface. The fix (tracked in
[#859](https://github.com/samcat116/strato/issues/859), PR
[#863](https://github.com/samcat116/strato/pull/863)) splits the gate per call
site — `iam:setPolicy` for bindings, `quota:manage` for quotas,
`project:delete` for deletion, `project:transfer` for transfer — and leaves
`project:update` only on metadata edits.

### Benign edge cases the audit surfaced (no defect, worth recording)

- **`update_project` gated image creation** (`ImageController.create`) while
  every other resource create used a service-specific create permission. Both
  were editor tier, so this was not a privilege hole. STR-228 retired the
  inconsistency: image creation now asks `image:create` on the project.
- **`manage_ou` / `view_ou` are dead.** Folder-scoped authorization resolves to
  the *root organization's* `manage_members` / `view_organization` throughout
  (`ResourceQuotaController`, `OrganizationalUnitController`), so an org admin
  implicitly administers every folder. (STR-370 moved the folder routes onto
  `folder:create` / `folder:update` / `folder:delete`, decided at the
  organization and at the folder; the scope is still the organization, so a
  folder-level grant alone does not restructure the tree.) `DELETE
  /api/organizations/:id` likewise asks `org:delete` rather than `org:update`. The folder-level binding API
  ([#862](https://github.com/samcat116/strato/issues/862)) is where per-folder
  gates would start using these.
- **`manage_agents` gates site and floating-IP-pool creation** — cross-service
  verb reuse (`site`/`floatingip` creation asking `agent:manage`). Consistent
  and admin-tier; noted only so it is not mistaken for a mapping error.
- **Snapshot delete/restore/export** gate on the parent's `read` first, then the
  per-snapshot `delete`/`restore`/`export` action. The destructive privilege
  comes entirely from the second, per-snapshot check — correct, but the parent
  gate alone is only a read.

---

## 2. List endpoint → per-row mechanism

Every collection `GET` was classified by how it decides which rows the caller
may see. The correct mechanisms already in the tree are `ProjectVisibility`
(project-scoped resources), `req.canFilter` (per-row batch decision), and a
container gate whose action matches the rows' own privilege. The defect class is
a list gated only on **org membership** that then returns everything in scope —
the old "every org member sees every project" behaviour the SpiceDB replacement
was meant to remove.

### Fixed in this pass

| Endpoint | Was | Now |
| -- | -- | -- |
| `GET /api/projects` | org-membership filter, no per-row check | `ProjectVisibility` + `readableProjects` |
| `GET /api/organizations/:id/projects` | `requireMember` then all rows | `ProjectVisibility` + `readableProjects` |
| `GET /api/organizations/:id/ous/:ouID/projects` | `requireMember` then all rows | `ProjectVisibility` + `readableProjects` |
| `GET /api/quotas?level=project` | org-membership filter | project rows filtered on `project:read` |

The project-list leaks are STR-113
([#870](https://github.com/samcat116/strato/issues/870)); the `/api/quotas`
project-row leak is the same class, found in this pass.

### Already correct (per-row filtered)

`GET /api/vms`, `/api/sandboxes` (`canFilter`); `/api/volumes`, `/api/networks`,
`/api/security-groups`, `/api/floating-ips`, `/api/dns-zones`
(`ProjectVisibility`); `/api/sites`, `/api/agents`, `/api/agent-enrollments`,
`/api/floating-ip-pools` (`canFilter`); `/api/users`
(`UserDirectoryVisibility`). Nested lists whose rows have no identity apart from
their parent — a VM's operations/logs/snapshots, a project's members/service
accounts, the IAM policy/role/guardrail lists gated on `iam:readPolicy` of the
owner — correctly use a container gate whose action matches the rows.

### Fixed in the aggregation pass ([#882](https://github.com/samcat116/strato/issues/882))

The deferred aggregation leaks are closed. The design question they were
deferred on — admin-gate the aggregate or filter the whole tree per-row —
resolved to *filter*: `HierarchySnapshot.readable(on:)` narrows one loaded
snapshot through three batched decisions, and the tree, the flat dump and the
summary are all assembled from it, so there is one answer rather than three.

| Endpoint | Was | Now |
| -- | -- | -- |
| `GET /api/organizations/:id/resources` | the org's entire VM fleet, projects, folders, quotas | snapshot narrowed on `project:read` / `folder:read` / `vm:read`; folders from `decidedFolders` |
| `GET /api/organizations/:id/hierarchy` | VM summaries for every project | same snapshot; ancestor folders retained only to keep the tree connected |
| `GET /api/organizations/:id/resources/summary` | org-wide usage + per-quota compliance | same snapshot, so the totals count what the tree would show |
| `GET /api/organizations/:id/search` / `GET /api/hierarchy/search` | matching folders/projects/VMs org-wide | `HierarchySearchService.readable`, one batch per result kind |
| `GET /api/organizations/:id/ous`, `.../ous/:ouID/ous` | the org's whole folder structure | `folder:read` per folder |
| `GET /api/organizations/:id/path/:type/:id` | folder/project/VM names for an arbitrary entity | `HierarchyPathResolver.visibleComponents`, one batch per component type |
| `GET /api/organizations/:id/ous/:ouID`, `.../ous/:ouID/tree` | any folder in the org and its whole subtree, by id | `folder:read` on the folder; the tree decides each descendant in one batch, leaves out unreadable ones and lists a readable folder beneath one under its nearest readable ancestor (STR-371) |

One row survives without a decision of its own, documented at the call site:
folders on the path down to a readable project — dropping those disconnects the
tree, and the project's own materialized `path` names them anyway. It only
applies to the nested tree; flat consumers read `decidedFolders` and never see
them.

Organization-scoped quotas no longer ride the handler's `view_organization`
gate. A quota is not only a limit: `ResourceQuotaResponse` ships `usage` and
`utilization` off the stored counters, `/api/quotas/:id/usage` measures them
fresh with a per-VM breakdown, and `/resources/summary` derives per-quota
compliance. Those are one quantity — `QuotaEnforcementService` writes the
counters straight from `QuotaUsageAggregator.measure` — and for an
organization-scoped quota it is the organization's whole vCPU, memory and VM
consumption. That makes the quota the scalar form of the inventory these
endpoints filter per row, so every door onto it now asks `quota:read` on the
node the quota hangs on (`QuotaVisibility`):

| Route | Was | Now |
| -- | -- | -- |
| `/resources`, `/hierarchy`, `/resources/summary` | org-scoped rows kept on the handler's `view_organization` | `quota:read` in `HierarchySnapshot.readable(on:)` |
| `GET /api/quotas` | `org:read` for org/folder rows, `project:read` for project rows | `quota:read` for every scope |
| `GET /api/quotas/:id`, `GET /api/quotas/:id/usage` | `verifyQuotaAccess` → `requireMember` / `requireProjectMember` | `quota:read` |

Unlike the `org:read` that admits a *container*, `quota:read` is role-derived,
so bare membership does not reach it, while anyone with a viewer role at
organization level already sees the rows the total is drawn from. Gating one
field or one route would only have moved the number: an earlier revision of
this work decided `quotaCompliance` alone, leaving the same figures on the row
DTO across three endpoints and, fresher still, on `/api/quotas/:id/usage`.

The check node must follow `QuotaUsageAggregator.projects(of:)` — project,
then folder, then organization — since that is what decides the rows the
measurement sums. `QuotaComplianceService.quotaScope` and
`ResourceQuotaResponse.init` walk the opposite order for their own descriptive
purposes; copying either would gate a wide measurement on a narrow node and
nothing would fail.

`GET /api/organizations/:id/search` was additionally **500ing for every
caller**: it declared its folder join inside an `.or` group, which Fluent drops
from the emitted SQL while keeping its filter, so the statement named a table it
never joined. Nothing covered the route.

### Open findings (documented, not fixed)

None left. The leaks once listed here are described below as fixed, and the
weaker container gates at the end of this section are still worth revisiting.

Fixed since: `GET /api/projects` took its candidates from membership rows, so a
binding reaching a project in an organization the caller is not a member of was
hidden from the list while the item route allowed it. The candidates now come
from the caller's grants (`ProjectVisibility`), and a system admin's list covers
every project, as their other lists already did (STR-410). `GET /api/organizations`
still takes its candidates from membership but now decides `org:read` on each
row, so a guardrail or a restricted credential narrows it like the item route.

Also fixed: `GET /api/organizations/:id/groups` and the group item and member
routes listed every group, with member emails, to any organization member. The
group routes now decide `group:read` for reads and `group:manage` for
mutations, on the organization (groups are not IAM nodes). Bare membership
carries neither, so a member needs at least `viewer` to see groups. The two
project create routes moved the same way, from `org:read` to `project:create`
on the organization or folder the project goes in.

`GET /api/organizations/:id/webhooks` returned every subscription, including
delivery URLs, to any organization member. Webhooks, SSF streams, SCIM tokens,
and registry pull secrets borrowed `org:read`, `org:update`, or
`iam:setPolicy`; each now decides a `read` and a `manage` action of its own
(STR-410).

Weaker container gates worth revisiting (SUSPECT, not confirmed leaks):
`GET /api/projects/:id/images` (`view_project` where `image` is its own node
type with per-image guardrails), DNS record lists and VM/sandbox/volume snapshot
lists (container `read` where the item routes authorize on the child node type).
Each is defensible — a child cannot outlive its parent's read grant — but none
honours a row-level forbid the way its item route does.

---

## 3. The parallel credential-scope system (STR-115) — resolved

API keys and CLI sessions carried a `read`/`write`/`admin` scope enforced by
`APIKeyScopeMiddleware` from the HTTP method alone, entirely outside Cedar: a
request had two independent ways to be denied, only one of which the evaluator
knew about.

Fixed in STR-115 and completed in STR-227. A credential now carries a **restriction** in the ordinary
action and node vocabulary, and the intersection `bindings ∩ restriction` is
evaluated by a tier-1 Cedar forbid, so a restriction refusal is an ordinary
decision-log row with a tier and a determining policy id, and guardrails ceiling
credentials for free. STR-227 backfilled every historical credential and
removed the persisted and public scope vocabulary. See
[`iam.md`](../../architecture/iam.md#credential-restrictions) for the model and the three
behaviour tightenings it carried;
[#873](https://github.com/samcat116/strato/issues/873) tracked the work.

STR-203 closed the one consequence that survived the cutover: the two guarded
*collection* routes gate on a **substituted** question (`view_organization` on
the acting organization, standing in for the per-row check the handler does), and
intersecting a restriction with that question denied a project-scoped credential
the very list it was minted for. Those checks are now membership probes — the
ceiling is suspended for them and applied downstream, where there is an act to
apply it to — and the same treatment covers the `?organization_id=` narrowing
filter, which can only ever subtract rows a per-row check has already decided.

The `scope_denied` row this audit added became `credential_restricted`, and now
covers only the surfaces that authorize by row scoping rather than by deciding
(the identity plane, and handlers that declare row scoping) — the one credential-denial
class still outside the evaluator, and deliberately so, since those routes name
no action to intersect against.

---

## What still isn't structurally prevented

`AuthorizationMiddleware` already fails boot on an unclassified route and fails
the test suite on a handler, reading or mutating, that served without evaluating
any decision (reads since STR-410). It does **not** catch a handler that
evaluates the *wrong* action, nor a list that decides its container and then
returns the rows inside it without deciding each one. The two guards this audit
adds (privilege-tier table; credential-denial attribution) close the first-point
and third-point acceptance items.

STR-115 left one residual, closed by STR-410: an action-list restriction with no
node scope could still reach admin *reads*, because those surfaces had no action
to check it against. They ask `platform:*` actions on the platform node now, and
write a decision row like everything else. See
[`iam.md`](../../architecture/iam.md#the-deployment-is-a-resource-type).
