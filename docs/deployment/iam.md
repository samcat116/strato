# IAM & Access Configuration

This page covers the operator settings that decide who can sign in and how
programmatic clients authenticate. The model behind it, with policies and the
org → folder → project hierarchy, is in
[IAM architecture](../architecture/iam.md).

## Self-registration

`SELF_REGISTRATION_ENABLED` (Helm: `strato.selfRegistrationEnabled`) controls
whether visitors can create their own accounts from the sign-in screen. The
first account can always be created, so first-run setup works with it disabled.
See [Self-registration](./overview.md#self-registration) for the full semantics
and the bootstrap path.

By default, self-registration leaves the account without an organization.
To grant new self-registered users bare membership in an existing organization,
set `DEFAULT_ORGANIZATION_ID` to its UUID on the control plane. During upgrades,
set this explicitly if you want to keep automatic enrollment. The setting also
protects that organization from deletion. Organization names have no special
meaning. The bootstrap administrator, invite claims, subsequent logins and
additional passkeys do not trigger automatic membership.

For Docker Compose, add `DEFAULT_ORGANIZATION_ID` to the deployment's `.env`.
For Helm, add an entry to the top-level `extraEnv` list in your values file.
Replace the example UUID with the ID of your organization.

```yaml
extraEnv:
  - name: DEFAULT_ORGANIZATION_ID
    value: "1f2dacf3-9353-4bee-aca3-d21412636eb4"
```

## WebAuthn (passkeys)

Interactive sign-in is WebAuthn only; there is no password fallback.

| Variable | Meaning |
|---|---|
| `WEBAUTHN_RELYING_PARTY_ID` | The domain, without scheme or port |
| `WEBAUTHN_RELYING_PARTY_NAME` | Display name browsers show during registration |
| `WEBAUTHN_RELYING_PARTY_ORIGIN` | The exact URL users visit — scheme, host, and port must match |

Both deployment paths derive them from your hostname (`setup.sh`, or the
chart's `strato.webauthn.*` values). See
[WebAuthn hostname requirements](./overview.md#webauthn-hostname-requirements)
for the origin rules and [WebAuthn debugging](../debugging/webauthn.md) for
troubleshooting.

## OIDC single sign-on

OIDC providers are configured per organization through the API or UI, not
environment variables. A provider can also map ID-token claims onto the
authorization model:

| Field | Meaning |
|---|---|
| `groupsClaim` | The ID-token claim holding group or role values (for example `groups`). Unset disables claim mapping. |
| `groupMappings` | `{claimValue, groupID}` pairs. Mapped groups are IdP-managed: every login adds or removes the user to match the token. Groups in no mapping are never touched. A mapped group holds people only: machines can't be added to it, and a group with machines can't be mapped. |
| `adminClaimValues` | Claim values that make someone an administrator of the organization. Every login gives or takes this. The last admin is never demoted, so a misconfigured IdP cannot lock the org out. |
| `roleMappings` | `{claimValue, role}` pairs that grant the built-in role `viewer`, `operator`, `editor` or `admin` in the organization from IdP claims. |
| `defaultRole` | Built-in role for just-in-time provisioned users when no claim matches. Unset means bare organization membership. |

Login makes a policy for the role, and the Policies page shows it as made by
sign-in. Later logins change only that policy. Access that somebody gave by hand
stays, also when the person loses the group at the IdP.

Setting any of the last four, and every later change to a provider that has one,
takes `iam:setPolicy` on the organization on top of `org:manageSignIn`. The built-in
`admin` role has both.

### What Strato checks and sends

**Issuer.** The `issuer` in a provider's discovery document has to belong to the
URL that the document came from. Otherwise a provider can't be added with that
URL, moved to it or tested, and the message names both values. Microsoft's shared and named tenants
are the exception, as their documents name a tenant by its ID or by a
placeholder.

**Client secret.** Strato sends it in the form of the token request
(`client_secret_post`), or in an HTTP Basic header when the provider's document
only offers that. A provider added before Strato read this from the document
gets the form first and the header when it refuses the form. **Test** on the
provider stores what the document says.

### Sign-in link

**Organization > OIDC** shows a link that people can bookmark, such as
`https://strato.example.com/login?org=Acme+Labs`. With one enabled provider it
goes straight to the identity provider. With several, people choose one first.
Add `&next=/vms` to open a certain page after sign-in.

The link carries the organization's name, so renaming the organization breaks
links that people saved. Use the name as the page shows it, not a shortened form
such as `acme-labs`.

### Linking existing accounts

A provider can link an existing account only when all of these hold:

- The provider's organization created the account through SCIM, and the user
  is still a member.
- The account is active, has no provider or subject already set, and is not a
  system administrator.
- The provider's `sub` matches the SCIM `externalId`, or the provider supplies
  a matching verified email.

Joining an organization never authorizes its provider to sign in as a local
user. Local users sign in with their passkeys.

::: warning SCIM accounts without a recorded organization
A SCIM-provisioned account whose `users.scim_organization_id` is empty has no
verified owner. OIDC sign-in is blocked for it, and SCIM cannot update,
deactivate, or delete it. These writes return HTTP 409 and log the user and
requesting organization IDs. The account remains unchanged. To restore it, verify the original organization and
any stored provider and subject against your provisioning records, then set
`users.scim_organization_id` to that organization's UUID. Do not infer
ownership from memberships, current organization, or external IDs. Revoking
browser sessions does not revoke an account's API keys, passkeys, or role
grants; review those separately.
:::

## Organization invitations

From the organization's Members page, invite an existing account by email.

- The dialog names the account that uses the address. Check that it is the person
  you mean: people enter their own email address, and Strato doesn't verify it.
- The invitee accepts or declines in **Profile** or during onboarding.
- Admins can withdraw pending invitations on the Members page.
- Invitations expire after seven days; periodic maintenance removes expired
  ones.
- Acceptance checks the inviter's current authority and grants the membership
  and the access in the invitation together. The access is a policy, which
  admins can change later.

![A pending organization invitation in Profile with Accept and Decline actions](./organization-invitation.png)

API clients should treat a `201` from
`POST /api/organizations/{organizationID}/members` as a pending invitation. Send
the confirmed `accountID` and `username` along with `userEmail`. The UUID
prevents the invitation from going to another account even if the username and
email have both been reused;
`GET /api/organizations/{organizationID}/invitations/account?email=` looks it up. The
invitee lists their invitations with `GET /api/organizations/invitations` and
accepts one with
`POST /api/organizations/{organizationID}/invitations/{invitationID}/accept`.

## System admins

A system admin can do everything on the installation, in every organization. The
first account is one. Under **System > Users**, system admins can make others system
admin. Each has a policy, which can end on a day you choose, for example when
someone only helps with an upgrade. The **System Admin** badge next to a person
opens that policy, where you can change or delete it.

A service account can be system admin too, for scripts that run the installation. On
the Project Integrations page, **Make system admin** shows first what signs in as it, because
each of these identities becomes system admin with it. From then on, only system
admins can change or delete the account, change how it signs in, or delete its
project or organization. Give it an end date if the job is a short one. A stolen token
controls the whole installation until it expires.

One person must stay system admin without an end date and with an account that can
sign in. A service account doesn't count. Strato refuses to remove the last person.
If nobody can sign in as system admin any more, use
[`grant-platform-admin`](./docker-compose.md) on the server.

From the API, it is a policy like any other:

```json
{
  "name": "ana-system-admin",
  "effect": "allow",
  "permissions": ["system-admin"],
  "who": [{ "type": "user", "id": "1f2dacf3-9353-4bee-aca3-d21412636eb4" }],
  "where": [{ "type": "platform", "id": "00000000-0000-0000-0000-0000000000ff" }],
  "until": "2027-02-01T00:00:00Z"
}
```

For a service account, `who` has the type `service_account`. Send the same body to
`POST /api/policies/preview` first. Its `signIns` are the identities that sign in as
the account. Once you have checked them, add their IDs to the policy as
`confirmedSignIns`. Strato refuses the policy when something else signs in as the
account by then.

## Access left over from creating a resource

Creating a VM, a sandbox, a volume, a network or anything else inside a project
gives its creator no role on it. They reach it through their role on the
project, and lose it when they leave the project.

Older releases gave the creator a permanent `admin` role on each resource they
made, and upgrading does not remove those. Until you do, somebody taken out of
a project can still use what they created there. List who that affects:

```bash
docker compose run --rm bootstrap creator-grants --env production
```

Each line names a person, the resource, its project, and what they would lose:
all access, or the listed actions when another role still covers the rest. The
command changes nothing. Give anyone who should keep access a role on the
project, then remove the old roles:

```bash
docker compose run --rm bootstrap creator-grants --remove --env production
```

It prints the same list, removes the roles, and writes one
`iam.creator_grants_removed` audit event per person. This cannot be undone.
Creators of projects and organizations stay admins.

## Before updating: stop the older servers

Stop every control plane server of the older version before you start the new one.
They can't work on the updated database. `./update.sh` and the Helm chart do this by
themselves.

## Before updating: custom roles, guardrails and custom policies

Policies are now the only rules, so custom roles, guardrails and custom policies
written in Cedar no longer exist. If your installation has none, skip this. If one is
left, the new version doesn't start: it names each one and changes nothing in the
database. `./update.sh --check` says so beforehand.

The version `main-418130500974` can still convert them. Update to it first:

```bash
./update.sh main-418130500974
docker compose run --rm bootstrap convert-rules --env production
```

The second command changes nothing. It lists each rule and what becomes of it:

- **`becomes the policy`**: a guardrail becomes a block in the same place, a custom
  policy an allow or a block. The lines below it show the whole policy. It is set
  where the rule was set, so the same people can change it. If the rule's text names
  a smaller place, the condition does too.
- **`copied into 12 policies`**: a custom role is written out in every policy that
  uses it, and the role goes. From then on, changing one of those policies changes
  only that one. Before, changing the role changed all of them.
- **`REMOVED`**: the rule decides nothing, for example a role that nobody has. The
  line says why.
- **`BY HAND`**: a policy can't say this, for example that everyone is allowed
  something. The line says what to do instead. The new version doesn't start until
  you have done it.

The command then makes the policies as a trial, asks who can do what before and
after, and undoes them. If one answer differs, it lists it and converts nothing. In
a large installation it asks about a sample. When you agree with the list, convert
the rules:

```bash
docker compose run --rm bootstrap convert-rules --apply --env production
```

There is no command to undo this, so make a database backup first. Then update to the
version you want.

`/api/iam/roles`, `/api/iam/guardrails` and `/api/iam/policies` are gone, and so are
`strato role`, `strato guardrail` and `strato custom-policy`. Scripts that use them
need [policies](../guide/cli.md#give-access-with-policies). Sign-in providers name
a built-in role by its name: `role` and `defaultRole` replace `roleID` and
`defaultRoleID`, which held an ID. In access decisions, `policy-<id>` takes the place
of `role-<id>` and `guardrail-<id>`.

## Before updating: check what machines may do

Service accounts, VMs, and sandboxes used to be refused by most of the API,
whatever their role said. A service account with the editor role could read,
and little else. Now the role counts in full, as it does for people: editors
create and delete, admins create projects, and **operators and above run
commands in the sandboxes their role covers**. Commands in VMs still take a
permission that no built-in role has, and one that a machine already holds now
works too.

List who that affects before you start the new control plane. Fetch the new
release, stop the old control plane, and run only this command at first:

```bash
docker compose pull
docker compose stop control-plane
docker compose run --rm bootstrap machine-access --env production
```

Each line names a machine, its role, where it has it, and the permissions that
are new to it. Machines that can run commands come first. The command removes
nothing, but it brings the database up to date like any start of the new
release. Lower or remove the roles that are too much, then start the control
plane.

People with the admin role on a folder can do more as well: they rename and
delete that folder and add folders inside it without a role on the
organization. Moving a folder takes permission on the folder, on every place it
leaves, and on the place it goes to.

## After updating: roles become policies

At its first start, the control plane gives every role a policy that says the
same: this role, for this person or machine, in this place, until the same end.
Nobody's access changes, and there is nothing to do. If a role can't be turned
into a policy, it keeps working and the log names it.

Access decisions in the log show the policy (`policy-<id>`, tier `policy`) where
they showed the role before (`role-<id>`, tier `grant`). Adjust alerts and
reports that look for those.

Some things work differently from then on:

- **Login no longer takes away what it didn't give.** With a role mapping, a login
  used to replace whatever role somebody had in the organization. Now it changes
  only the policy that login made. To find access that people gave by hand, open
  **Policies** and look for those without "Made by sign-in". Roles from before the
  update count as made by sign-in when nobody is recorded as having given them and
  their person signs in through a provider that maps roles.
- **Giving access takes the permission to do so.** Someone with `org:update` and
  without `iam:setPolicy` can still invite people, but only without access.
- **The endpoints and commands that gave one role are gone**: members and groups
  of projects and folders, `workload-grants`, `resource-bindings`, `project-role`
  of service accounts, `project-grant` of VMs, and roles of organization members.
  Scripts that use them need [policies](../guide/cli.md#give-access-with-policies).

## After updating: machines in groups

VMs, sandboxes and service accounts can be in groups. A policy whose condition says
`principal in Group::"..."` without `principal is User` counts for the machines you
add.

## After updating: members of synced groups

A group that SCIM or sign-in fills can no longer be changed by hand where the
provider decides. Add and remove those people at your identity provider.

Before, somebody could add a person to such a group by hand, and nothing showed
it. Nobody is removed by the update. Open **Access**, **Groups**: groups with a
provider say so in their row. **Manage** lists the people that the provider
didn't name. At first those are all members from before the update. SCIM confirms
people when it sends the group's members again, so start a full sync at your
provider. Sign-in confirms people when they sign in. Then check who is left, and
remove those who don't belong there.

When the organization has no working SCIM token, or the sign-in provider is off,
the groups it filled can be changed by hand again.

## After updating: labels in policies

Policies can name people and machines by the labels of their groups, and cover only
what has a label.

Whoever may change a label then decides who a policy counts for. Changing labels
takes `label:manage`, and [locking a key](../architecture/iam.md#labels-in-conditions)
keeps that with the admins above a project.

## After updating: a permission for each job

Some jobs used to take a permission that was meant for something else. Now each
has its own, so an auditor can read the audit log without being able to change the
organization:

| Job | Permission | Included in |
|---|---|---|
| Read the organization's audit log | `org:readAuditLog` | `org:update` |
| Set up sign-in providers | `org:manageSignIn` | `org:update` |
| Invite and remove members | `org:manageMembers` | `org:update` |
| List agent enrollments | `agent:readEnrollments` | `agent:manage` |
| Create and revoke agent enrollments | `agent:manageEnrollments` | `agent:manage` |
| Create sites | `agent:createSite` | `agent:manage` |
| Create floating IP pools | `agent:createFloatingIPPool` | `agent:manage` |

There is nothing to change. Policies, API keys and policy files that say `org:update` or `agent:manage` still allow and block the same things.
Removing a member or changing what they may do also takes `iam:setPolicy`.

Read-only API keys can do two things they couldn't before, if the person behind
them can: read the audit log of an organization and list agent enrollments.

## After updating: system admins are policies too

Each system admin gets a [policy](#system-admins) that says so, and stays system
admin. There is nothing to do.

`users.is_system_admin` is gone from the database. Reports that read it should use
`GET /api/users`, which also knows system admins with an end date.

## Decide access by label

A policy can cover only what has a label. This one keeps everyone from deleting
VMs labeled `class=production` in an organization:

```yaml
name: keep-production
block: [vm:delete]
who: everyone
where:
  - organization: acme
    label: class=production
unlabeled: allow
```

Labels aren't inherited, so label the VMs, not their project. Before you rely on a
label, count what lacks it:

```bash
curl -fsS "$STRATO_URL/api/iam/label-coverage?nodeType=organization&nodeId=$ORG&key=class" \
  -H "Authorization: Bearer $TOKEN"
```

Project admins may change labels in their project, which would let them get around
such a policy. When you save one that blocks at an organization or folder, Strato
therefore locks the label keys that it depends on: from then on, only people with
`label:manage` at that place can set, change or remove them. Find the locks under
**Locked Labels** in the organization's settings and on each folder's page. See
[labels in conditions](../architecture/iam.md#labels-in-conditions) for the details.

## Programmatic credentials

| Credential | Prefix | Scope |
|---|---|---|
| CLI login | `st_`, `rt_` | Acts as the user who approved it; can be [bound to a key](../architecture/iam.md#cli-logins-bound-to-a-key) of the client |
| CI service account login | `sat_` | Acts as one service account after an outside OIDC token exchange; expires within one hour and ends when its trust is removed |
| API key | `sk_` | Acts as the user who created it |
| SCIM token | `scim_` | One organization's SCIM provisioning endpoints |
| JWT-SVID | — | A registered workload or service account |

**CI service account logins.** Give each CI purpose a service account, a narrow
outside OIDC trust, and only the access it needs. The CI job exchanges its
issuer's short-lived token for a Strato `sat_` token; it stores no Strato API
key. [Set up GitHub Actions, GitLab CI, or another issuer](../guide/ci-oidc.md).
The control plane needs outbound HTTPS access to the issuer, and the job needs
inbound access to the control plane. Removing a trust immediately invalidates
tokens issued through it. An operator who sets `OIDC_DISCOVERY_ALLOWED_HOSTS`
replaces the built-in issuer host list; include every host still in use.

**API keys.** A key can do everything its owner can unless it carries a
restriction. A restriction limits the key to a set of actions (for example
`vm:read`, `vm:*`, or `read` for every read action) and optionally to one
project, folder, organization, or resource. See
[Credential restrictions](../architecture/iam.md#credential-restrictions). A key
created with an expiring key expires no later than that key, and one created with
a CLI login no later than the login would if it weren't used again (at most 30
days). Create keys that last longer in the web UI.

**CLI logins.** A client whose login is bound to a key signs every request, and
the signature holds the time. A proxy that keeps an upload until it is complete before
passing it on makes the signature too old after 5 minutes. The bundled nginx
configuration passes uploads on at once. If you use another proxy, turn request
buffering off for `/api`, for example with
`nginx.ingress.kubernetes.io/proxy-request-buffering: "off"` for ingress-nginx.

**SCIM tokens.** Listing them needs `scim:read` and managing them
`scim:manage`; the `admin` role carries both. An identity provider can search
users by `id`, `externalId`, `userName`, `displayName`, `emails`, and `active`,
and groups by `id`, `externalId`, `displayName`, and `members`. Conditions can be
joined with `and`. Any other filter gets HTTP 400 with `invalidFilter`. Results
can be sorted by the same attributes, except `members`, and by the parts of
`name`, `meta.created`, and `meta.lastModified`.
`/Schemas` lists what Strato stores, and `If-Match` keeps two writers from
overwriting each other.

An identity provider that removes someone and adds them again later creates a new
account. It has none of the old one's passkeys, sessions, API keys, groups or
roles. The old account stays for the audit log, under the name `removed-` and its
ID. A username or email address that anyone else has still gets HTTP 409.

**JWT-SVIDs.** With `SPIFFE_JWT_SVID_AUTH_ENABLED=true` (Helm:
`spire.controlPlane.jwtSvidAuth.enabled`), registered workloads authenticate to
the HTTP API with short-lived JWT-SVID bearer tokens minted by SPIRE. This is
off by default because it widens the credential surface from mTLS-only to
bearer tokens. It requires `SPIRE_ENABLED` and `SPIRE_SERVER_API_ADDRESS`.
`SPIFFE_JWT_AUDIENCE` and `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL` are in the
control-plane environment table in [Deploying agents](./agents.md).

**Guest JWT-SVIDs.** Issuing JWT-SVIDs to VMs and sandboxes is a separate,
default-off surface. Set its relying parties with `GUEST_IDENTITY_AUDIENCES`
(Helm: `spire.controlPlane.guestIdentity.audiences`). `GUEST_IDENTITY_JWT_TTL`
and `GUEST_IDENTITY_JWT_MAX_TTL` bound the bearer credential's lifetime. See
[Guest identity](./guest-identity.md).

Session lifetime (`SESSION_TTL_SECONDS`) and session storage are covered in the
[deployment overview](./overview.md#session-lifetime).
