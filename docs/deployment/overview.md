# Deployment Overview

This page is the index for operators: how to deploy the control plane, which
page covers each task, and the three settings every deployment shares (session
lifetime, self-registration, and the WebAuthn origin).

Strato has two supported deployment paths. Both generate strong credentials on
first run and ship no insecure defaults:

- **[Docker Compose](./docker-compose.md)** — one host; the fastest way to a
  real deployment.
- **[Kubernetes (Helm)](./kubernetes.md)** — clusters and multiple replicas.

VMs and sandboxes run on **[agents](./agents.md)**: Linux hypervisor hosts that
you enroll with one command.

## Operator path

1. Choose the deployment and configure the exact browser origin and TLS.
2. Complete first-administrator setup and decide how other users are provisioned.
3. Expose the agent mTLS and SPIRE endpoints, then enroll a Linux hypervisor.
4. Configure site networking and image storage before validating a workload.
   The Helm chart's default image storage is ephemeral; use
   [S3 in production](./kubernetes.md#image-storage-use-s3-in-production).
5. Check readiness, logs, and metrics, and rehearse upgrade and recovery.

The [getting-started guide](../guide/getting-started.md) gives the first-run
sequence. The [documentation map](../documentation.md#operator-tasks) lists
specialized procedures.

## What's where

### Control plane

| Page | Covers |
|---|---|
| [Docker Compose](./docker-compose.md) | The single-host stack: setup, services, secrets, `.env` settings, upgrades |
| [Kubernetes (Helm)](./kubernetes.md) | The chart: Gateway exposure, credentials, SPIRE, production values, upgrades and rollback |
| [Health checks](./health-checks.md) | The `/health` endpoints, probes, graceful shutdown, blue/green cutover |
| [Rate limiting](./rate-limiting.md) | Request throttling, auth lockout, proxy trust for client IPs |
| [Key service](./key-service.md) | The keys that sign VM and sandbox certificates: backup, restore, changing secrets |
| [Sandbox previews](./sandbox-previews.md) | The wildcard origin that shows ports inside sandboxes to a browser |

### Hypervisor hosts

| Page | Covers |
|---|---|
| [Agents](./agents.md) | Host requirements, enrolling nodes, updates, agent configuration, mTLS, host telemetry |
| [Hosts with one network card](./single-nic-ovn.md) | Moving a host's addresses onto the uplink bridge so floating IPs work |
| [Ceph storage](./ceph.md) | A Ceph cluster per site for volumes that every host can reach |
| [Host memory density profile](./host-memory-profile.md) | Opt-in compressed swap, huge pages, and KSM on a hypervisor |

### Identity and access

| Page | Covers |
|---|---|
| [IAM & Access](./iam.md) | Self-registration, WebAuthn, OIDC claim mapping, programmatic credentials |
| [Guest identity](./guest-identity.md) | SPIFFE certificates for VMs and sandboxes: turning them on, diagnosing, incident response |
| [Shared Signals (SSF)](./shared-signals.md) | Receiving IdP security events (session revocation, user disable) |

### Networking

| Page | Covers |
|---|---|
| [Resolving names from outside](./outside-dns.md) | Letting your own network look up Strato names: BIND, Unbound, Windows, macOS, Tailscale |

### Monitoring

| Page | Covers |
|---|---|
| [Logging](./logging.md) | Capturing stdout logs reliably; the HTTP request log |
| [Audit logging](./audit-logging.md) | The who-did-what trail: event types, backends, retention |
| [Observability](./observability.md) | OTel metrics and traces, the metric catalog, the alert runbook |

## Session lifetime

Browser sessions live in Valkey and expire after a period of inactivity. Every
request slides the expiry, so only abandoned sessions are reclaimed.

| Variable | Default | Meaning |
|---|---|---|
| `SESSION_TTL_SECONDS` | `604800` (7 days) | Idle window in seconds. It bounds inactivity, not total session age. A value under 60 stops startup. |

When `HTTP_TLS_ENABLED=true`, Strato automatically offers [Device Bound Session
Credentials](https://developer.chrome.com/docs/web-platform/device-bound-session-credentials)
after passkey or OIDC sign-in. Existing sessions, browsers that ignore the offer,
and HTTP deployments keep the ordinary session cookie. No additional setting is required.

After enrollment, the browser must also present a ten-minute `__Host-strato-dbsc`
cookie. It renews that cookie by signing a challenge with the device key. Losing
the key requires a fresh sign-in. Logout, account disablement and session
revocation also stop renewal. The ten-minute limit applies to the companion
cookie independently of the idle window above.

Terminate HTTPS with a trusted certificate and forward `/auth/dbsc/*`, cookies,
and the `Secure-Session-*` and `Sec-Secure-Session-Id` headers intact. Preserve
the refresh endpoint's 403 response and challenge header. Exclude these headers
and cookies from access logs.

If the session store uses a custom Valkey ACL, allow `EVAL` as well as the
session read and write commands. Strato compares the stored session before
saving changes so concurrent requests cannot consume the same challenge or
restore a revoked binding.

By default sessions share the Valkey instance that the coordination layer uses.
Coordination is fail-open and session storage is not, so a coordination problem
on a shared instance can log everyone out. Give sessions their own endpoint
with `SESSION_VALKEY_*`; see
[Splitting session storage](./docker-compose.md#splitting-session-storage).

## Self-registration

By default anyone who can reach the sign-in screen can create an account.
Deployments that provision users through invitations, SCIM, or SSO turn this
off with `SELF_REGISTRATION_ENABLED=false` (Helm:
`strato.selfRegistrationEnabled: false`). The sign-in screen then stops
offering account creation and `POST /api/users/register` is refused.

- **The first account can always be created**, whatever the setting says: an
  installation with no users has no administrator who could invite anyone. You
  can therefore ship the setting disabled from day one.
- To seed the first account from a terminal instead, use
  `bootstrap --admin-email`, which prints a claim link for registering a
  passkey. See
  [Docker Compose](./docker-compose.md#seeding-the-first-administrator-from-the-command-line).
- The setting gates account creation only. Sign-in, invitations, SCIM
  provisioning, and SSO are unaffected.

## New releases

The web UI tells system administrators when a newer Strato release is out, above
the version number at the bottom of the sidebar, with a link to its release
notes. It only informs: nothing is updated by itself.

The notice leads to **System > Updates**. Before you start an update, click
**Check Hosts** there to see for each host:

- what the update changes, and which of it you have to do yourself
- what is interrupted and for how long
- what would stop the update, such as software that is too old

For this, each host's agent downloads the new version's agent, asks it, and
removes it again. Nothing on the host changes. A host can be checked once its
agent has this feature, so not while it is offline or runs an older version. The
same page shows hosts that are behind after the control plane was updated.

- **What is sent:** the control plane asks `api.github.com` for the latest
  release, at most every six hours and only while a system administrator has the
  web UI open. If a build of the main branch runs, it also sends that build's
  commit, to learn whether the release is newer. Nothing else about the
  installation is sent, and browsers don't contact GitHub until someone opens the
  release notes.
- **Without internet access** nothing is shown and everything else works as
  before. The control plane logs the failed check, at most once an hour.
- **To turn it off,** set `RELEASE_CHECK_ENABLED=false` (Helm:
  `strato.releaseCheckEnabled: false`).

A release is shown once hosts can download its agent, which is up to an hour
after it is published.

## WebAuthn hostname requirements

Strato signs users in only with WebAuthn passkeys, which browsers gate behind
strict origin rules. A mismatch is the most common first-run problem.

1. **HTTPS is required** for any hostname except `localhost`.
2. **The configured origin must exactly match the URL in the browser**: scheme,
   host, and port. Both deployment paths set `WEBAUTHN_RELYING_PARTY_ID` and
   `WEBAUTHN_RELYING_PARTY_ORIGIN` from your hostname.
3. **Credentials are bound to the origin.** Users registered under one hostname
   cannot sign in under another; after a hostname change they register again.

### Troubleshooting

| Symptom | Cause |
|---|---|
| "Passkeys not supported" | Origin mismatch, or HTTP on a hostname other than `localhost` |
| "Invalid domain" | The relying party ID doesn't match the URL's domain |
| Registration fails silently | Check the browser console for WebAuthn errors; see [WebAuthn debugging](../debugging/webauthn.md) |
| Existing users can't sign in after a hostname change | Expected: credentials are origin-bound |
