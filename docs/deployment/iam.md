# IAM & Access Configuration

The deployment knobs that decide who can sign in and how programmatic
clients authenticate. The policy model itself — Cedar roles, bindings,
guardrails, the org → folder → project hierarchy — is documented in
[IAM architecture](/architecture/iam); this page is the operator-facing
configuration.

## Self-registration

`SELF_REGISTRATION_ENABLED` (Helm: `strato.selfRegistrationEnabled`) gates
whether visitors can create their own accounts from the sign-in screen.
The first account is always creatable, so first-run setup works with it
disabled — full semantics and the bootstrap path are in
[Self-registration](/deployment/overview#self-registration).

## WebAuthn (passkeys)

Interactive sign-in is WebAuthn only; there is no password fallback. Three
variables configure it:

| Variable | Meaning |
|---|---|
| `WEBAUTHN_RELYING_PARTY_ID` | The domain, without scheme or port |
| `WEBAUTHN_RELYING_PARTY_NAME` | Display name browsers show during registration |
| `WEBAUTHN_RELYING_PARTY_ORIGIN` | The exact URL users visit — scheme, host, and port must match |

Both deployment paths derive them from your hostname (`setup.sh`, or the
chart's `strato.webauthn.*` values). See
[WebAuthn hostname requirements](/deployment/overview#webauthn-hostname-requirements)
for the origin-must-match rules and troubleshooting.

## OIDC single sign-on

OIDC providers are configured per organization through the API or UI, not
environment variables. Beyond authentication, a provider can map ID-token
claims onto the authorization model:

- **`groupsClaim`** — the ID-token claim holding group/role values (e.g.
  `groups`). Unset disables claim mapping.
- **`groupMappings`** — `{claimValue, groupID}` pairs. Mapped groups are
  IdP-managed: every login adds/removes the user to match the token; groups
  in no mapping are never touched.
- **`adminClaimValues`** — claim values granting the org `admin` role. When
  set, the IdP is authoritative for the org role on every login (the last
  admin is never demoted, so a misconfigured IdP cannot lock the org out).
- **`roleMappings`** — claim value → custom org role, for granting roles
  beyond member/admin from IdP claims.
- **`defaultRole`** — role for just-in-time provisioned users when no claim
  matches: any role name or org-owned role ID (default `member`).

An organization’s provider can link an existing account only if that organization
created it through SCIM and the user is still a member. The account must be
active, have no provider or subject already set, and have no system admin
privileges. A single provider can match its `sub` to the SCIM `externalId`.
Otherwise the provider must supply a matching verified email. Joining an
organization never authorizes its provider to sign in as a local user.

### Upgrading existing OIDC links

Before rolling out STR-512, confirm that a platform administrator can sign in
with a local passkey. Stop serving logins on older replicas during the upgrade.
The migration preserves existing links for review and invalidates browser
sessions on non-OIDC-origin accounts with a stored OIDC subject. Local users
must use their passkeys. Accounts created by OIDC continue to sign in with
their existing provider and subject.

Older SCIM records have no reliable provisioning organization. Until ownership
is verified, OIDC sign-in is blocked and SCIM cannot update, deactivate or
delete these accounts. Plan the ownership review before rollout to avoid
interrupting offboarding. Verify the original organization and any stored
provider and subject against provisioning records, then record that
organization’s UUID in `users.scim_organization_id`. Do not
infer ownership from memberships, current organization, or external IDs.
Review historical provider changes, API keys, passkeys and role grants for
affected accounts. Revoking browser sessions does not revoke those credentials.

## Organization invitations

From the organization’s Members page, invite an existing account by email.
The invitee can accept or decline in **Profile** or during onboarding. Admins
can withdraw pending invitations on the Members page. Invitations expire after
seven days. Periodic maintenance removes expired invitations.
Acceptance checks the inviter’s current authority and grants the
membership and optional role together.

![A pending organization invitation in Profile with Accept and Decline actions](./organization-invitation.png)

API clients should treat a `201` from `POST /api/organizations/{organizationID}/members`
as a pending invitation. The invitee lists their invitations with
`GET /api/organizations/invitations` and accepts one with
`POST /api/organizations/{organizationID}/invitations/{invitationID}/accept`.

## Programmatic credentials

- **API keys** — `sk_`-prefixed bearer tokens, created per user, with
  `read` / `write` / `admin` scopes (`admin` implies `write` implies
  `read`). Safe HTTP methods need `read`, mutations `write`.
- **SCIM tokens** — `scim_`-prefixed bearer tokens, created per
  organization, for the SCIM provisioning endpoints. Listing them needs
  `scim:read` and managing them `scim:manage`; the `admin` role carries both.
- **JWT-SVIDs** — with `SPIFFE_JWT_SVID_AUTH_ENABLED=true` (Helm:
  `spire.controlPlane.jwtSvidAuth.enabled`), registered workloads
  authenticate to the HTTP API with short-lived JWT-SVID bearer tokens
  minted by SPIRE. Off by default (it widens the credential surface from
  mTLS-only to bearer tokens); requires `SPIRE_ENABLED` and
  `SPIRE_SERVER_API_ADDRESS`. Tuning knobs (`SPIFFE_JWT_AUDIENCE`,
  `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL`) are in the control-plane
  environment table in [Deploying agents](/deployment/agents).

Session lifetime (`SESSION_TTL_SECONDS`) and session storage are covered in
the [deployment overview](/deployment/overview#session-lifetime).

Guest VM JWT-SVID issuance is a separate, default-off surface. Configure its
relying parties with `GUEST_IDENTITY_AUDIENCES` (Helm:
`spire.controlPlane.guestIdentity.audiences`); `GUEST_IDENTITY_JWT_TTL` and
`GUEST_IDENTITY_JWT_MAX_TTL` bound the bearer credential's revocation window.
The hosting agent is authenticated by SVID mTLS and the control plane verifies
the VM's current placement before minting.
