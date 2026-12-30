# Audit Logging

The control plane keeps an audit trail of who did what: every API mutation,
authentication events (login, logout, registration, OIDC), and every request
allowed by the platform system-admin policy, including reads. This page covers
what is recorded, how to configure backends and delivery, and how to query and
retain the trail.

Authorization decisions have their own log; see
[Decision logs](../architecture/iam.md#decision-logs).

## What gets recorded

Each audit event captures:

- the actor (user, username snapshot, API key) and the organization. A service
  account or a workload has no user: `username` holds the SPIFFE ID it
  authenticated with, and the metadata adds `actorType` (`service_account` or
  `workload`), `actorId` and `actorName`;
- the HTTP method, path, and status;
- a parsed resource reference (type, id, action — for example `vms` /
  `<uuid>` / `start`);
- the client IP (`sourceIP`);
- `adminBypass`: whether the request was allowed by the system-admin policy.
  It is derived from the policies that determined the authorization decision,
  and makes admin activity filterable.

`sourceIP` is resolved through the shared proxy-trust configuration
(`RATE_LIMIT_TRUST_FORWARDED_FOR` / `RATE_LIMIT_TRUSTED_PROXY_HOPS`), counting
in from the right of `X-Forwarded-For`, so a client cannot forge the address on
its own audit events. See [Rate limiting](./rate-limiting.md#configuration).

Event types:

| Event type | When |
|---|---|
| `api.request` | Any API mutation (`POST`/`PUT`/`PATCH`/`DELETE` under `/api/`), any request allowed by the system-admin policy (including reads), and — when `AUDIT_INCLUDE_READS` is set — all reads. Denied requests (401/403) are recorded with their status. |
| `auth.login` / `auth.login_failed` | WebAuthn login success / failure |
| `auth.logout` | Session logout |
| `auth.register` | Passkey registration completing (also creates a session) |
| `auth.oidc_login` / `auth.oidc_login_failed` | OIDC callback success / failure |
| `auth.passkey_added` / `auth.passkey_removed` | Self-service passkey enrollment / removal (`/api/users/me/passkeys`). |
| `iam.cross_org_grant` | A role granted to a principal outside the resource's organization. The metadata names the principal and the role. |
| `iam.cross_org_revoke` | A cross-org principal's role revoked. |
| `dns.inbound_enabled` / `dns.inbound_disabled` | A system administrator let clients outside the overlay resolve a DNS zone, or stopped them. The metadata names the zone and its project. |
| `network.announcement_enabled` / `network.announcement_disabled` | Someone with `network:announce` made a site announce a network's private subnets outside, or stopped it. The metadata names the network, its project, its subnets and the site. |
| `identity.guest_identity_enabled` / `identity.guest_identity_disabled` | Certificates were turned on or off for a VM or sandbox, also by creating a VM with its identity on. A request that changes nothing leaves no event. |
| `identity.guest_identity_invalidated` | A guest's identity ended without being turned off. `reason` is `deleted`, `placement_changed` (the guest is on another host, and the old one is refused from now on) or `revoked` (an administrator deleted its registration). The first two only for guests with certificates on. |
| `identity.guest_svid_minted` / `identity.guest_svid_refused` | A host was given a credential for one of its guests, or refused one. See [Guest identity](#guest-identity) for which of them are recorded. |
| `identity.guest_signer_created` / `identity.guest_signer_replaced` / `identity.guest_signer_retired` | An organization got its certificate authority, got a new one because the key service no longer had the first, or was deleted. A replacement nobody planned means that the key service lost its data. |
| `vm.command.requested` | A durable captured command was accepted for dispatch. |
| `vm.command.completed` | A captured command reached a terminal result. A late exit after a timeout appends a second event with `correctsOutcome=timed_out`; it does not replace the timeout fact. |
| `vm.exec.requested` | An interactive VM exec session was accepted and minted. |
| `vm.exec.started` | The owning agent confirmed that the guest process started. |
| `vm.exec.ended` | An interactive session exited, was refused, timed out, disconnected, or was terminated by its operator. |
| `sandbox.exec.requested` / `sandbox.exec.started` / `sandbox.exec.ended` | The same three facts for a command in a sandbox, whether a client attached to it or `exec/run` ran it to its end. |
| `ssf.*` | Actions taken by the [Shared Signals](./shared-signals.md) receiver: `ssf.event_received`, `ssf.sessions_revoked`, `ssf.api_keys_deactivated`, `ssf.user_disabled`, `ssf.user_enabled`, `ssf.stream_verified`, `ssf.stream_updated`, `ssf.event_ignored`, `ssf.event_error`, `ssf.subject_unmatched`. |

### Guest execution metadata

Guest execution events use `resourceType=vms` or `sandboxes` and the guest's
canonical UUID as `resourceID`. They name the user, or the service account or
workload, that asked and, when one was used, the API key, so a coding agent with
its own key can be told from the person who owns it. `*.exec.requested` names
the key that asked for the session, and the later two events the key that
attached to it. The metadata is small and fixed:

- `argv` is the command encoded as a JSON array, preserving argument
  boundaries;
- `correlationID` is the durable command UUID or interactive session ID;
- `outcome` and `phase` describe the lifecycle transition;
- `exitCode`, `reason`, and `correctsOutcome` appear only when applicable.

`argv` is the exact accepted argument vector; the reason field is normalized
and bounded. Audit metadata never contains an environment variable, working
directory, stdin, stdout, stderr, captured command output, terminal frame, or
interactive transcript. The durable command result API remains the only place
captured output is returned.

Authorization and validation refusals appear as `api.request` events. The
guest-execution events add the accepted command or session correlation and the
asynchronous outcome. Refusal events omit raw error text, because validation
errors can echo caller-controlled environment variable names; the HTTP status
and resource reference remain available.

### Guest identity

Guest identity events use `resourceType=virtual_machine` or `sandbox` and the
guest's UUID as `resourceID`; signer events use `organization`. The metadata:

- `outcome` is what happened: `enabled`, `disabled`, `invalidated`, `issued`,
  `refused`, `created`, `replaced` or `retired`;
- `reason` is one of a fixed set, for example `not_placed_here`,
  `stale_placement` or `issuance_disabled`;
- `agentId`, `placementGeneration` and `spiffeId` say which host, which
  placement and which name it was about. After a move, `newAgentId` is where the
  guest is now, and the other two describe the placement that ended;
- `trustDomain` and `bundleSequence` describe a signer;
- `correlationID` is the request ID in the control plane's log. Events without a
  request behind them, such as a finished deletion, have none.

They never contain a private key, a signing request, a certificate, a bundle, a
token or guest traffic.

**Certificate renewals are not audited.** A guest renews every few minutes for as
long as it lives. For X.509 (`action=mint_x509_svid`) there is an event when the
answer to a host about a guest differs from the last one: the first certificate of
a placement, the first refusal, and the first certificate after a refusal. Every
request is in the control plane's log and in the
[metrics](./observability.md#guest-identity).

Two outcomes are never audited, because they say nothing about the guest and would
come once for each guest there is: `signer_unavailable` and `rate_limited`. Watch
the metrics for those.

The last answers are kept in Valkey for a day. If it loses them, some events
repeat; none is lost. Every guest JWT-SVID (`action=mint_jwt_svid`) is audited.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `AUDIT_ENABLED` | `true` | Master switch. |
| `AUDIT_BACKENDS` | `database` | Comma-separated destinations: `database`, `log`, `loki`, `webhook`. |
| `AUDIT_INCLUDE_READS` | `false` | Also audit `GET`/`HEAD`/`OPTIONS` API requests. Reads allowed by the system-admin policy are always audited. |
| `AUDIT_WEBHOOK_URL` | — | Destination for the `webhook` backend (required when enabled). |
| `LOKI_ENDPOINT` | — | Shared with VM console logs; required for the `loki` backend. |
| `AUDIT_RETENTION_DAYS` | — | Delete `audit_events` rows older than this many days. Unset (or non-positive) keeps events forever. |
| `AUDIT_SYNCHRONOUS` | `false` | Write ordinary audit events on the request path instead of in the background. Costs every mutation an insert (and any configured HTTP POST) of latency; intended for tests. Guest-execution request and domain facts remain buffered and fail open. |
| `AUDIT_MAX_QUEUE_DEPTH` | `2048` | Events that may await background delivery before the excess is shed. |
| `AUDIT_MAX_QUEUE_BYTES` | `67108864` | Approximate retained bytes allowed in the background queue (64 MiB). |
| `AUDIT_MAX_BATCH_SIZE` | `128` | Events one drain pass ships together; the `database` backend writes a batch as a single multi-row insert. Clamped to 1024 (see [Delivery](#delivery)). |
| `AUDIT_MAX_BATCH_BYTES` | `8388608` | Approximate payload bytes one drain pass may claim (8 MiB). A single larger event is shed visibly rather than retried as an oversized batch. |

### Backends

- **`database`** — persists events to the `audit_events` table. This is the
  default, and the backend the query API reads from; without it the
  `/api/audit-events` endpoints return nothing.
- **`log`** — emits one structured `audit_event` log line per event via the
  process logger, so events follow the control plane's normal log pipeline
  (stdout, and OTLP when log export is enabled — see
  [Logging](./logging.md)).
- **`loki`** — pushes events directly to Loki under `service_name=strato-audit`
  with an `event_type` label; the log line is the full event as JSON.
- **`webhook`** — POSTs each event as a JSON object to `AUDIT_WEBHOOK_URL`, for
  SIEM ingestion or custom collectors. Delivery is best-effort with a 5-second
  timeout; failures are logged and never fail the originating request.

Backends compose: `AUDIT_BACKENDS=database,loki,webhook` writes each event to
all three.

### Delivery

Recording an event only buffers it. A background task drains the buffer in
batches and writes every backend concurrently, so a Loki outage or a slow SIEM
delays the trail, never the API.

- **Events are not durable the instant the response returns.** A caller that
  reads `/api/audit-events` immediately after a mutation may not see the row
  yet. If you need an audit event committed before the client is told the
  mutation succeeded, set `AUDIT_SYNCHRONOUS=true` and accept the per-mutation
  latency.
- **Guest-execution events always use the background queue**, even with
  `AUDIT_SYNCHRONOUS=true`: the `api.request` events for guest-execution
  routes and the `vm.command.*`, `vm.exec.*`, and `sandbox.exec.*` events.
  Guest execution must not depend on audit availability.
- **Shutdown flushes the buffer** and waits for the batch being delivered
  before the database pools close. A graceful stop loses nothing unless a
  backend is still hung when the flush deadline expires; that case is logged.
- **The buffer is bounded** by `AUDIT_MAX_QUEUE_DEPTH` and
  `AUDIT_MAX_QUEUE_BYTES`, and each drained batch by `AUDIT_MAX_BATCH_SIZE`
  and `AUDIT_MAX_BATCH_BYTES`. When either queue limit is hit, or a single
  record exceeds the batch byte limit, the excess is dropped and counted. The
  control plane logs `Audit events shed under backpressure` with the running
  total and the limit reason (the first drop, then every hundredth). Sustained
  shedding means a backend needs attention or the queue limits need raising.
- **`AUDIT_MAX_BATCH_SIZE` is clamped to 1024.** A batch is one multi-row
  `INSERT`, and Postgres rejects a statement with more than 65535 bind
  parameters. A larger value is clamped and logged.

## Querying the trail

- `GET /api/audit-events` — system administrators only
  (`platform:readAuditEvents`); the full, cross-organization trail.
- `GET /api/organizations/:organizationID/audit-events` — organization admins;
  events scoped to that organization.

Both endpoints return newest-first pages:

```
GET /api/audit-events?eventType=api.request&adminOnly=true&from=2026-07-01T00:00:00Z&limit=100
```

| Query parameter | Meaning |
|---|---|
| `eventType` | Exact event type (`api.request`, `auth.login`, ...) |
| `userID` | Filter to one actor |
| `organizationID` | (Global endpoint only) filter to one organization |
| `resourceType` / `resourceID` | Apply both predicates to one resource. For VM history, use `resourceType=vms` and the canonical VM UUID. |
| `adminOnly` | `true` → only events allowed by the system-admin policy |
| `from` / `to` | ISO 8601 timestamps (epoch seconds also accepted) |
| `limit` / `offset` | Paging; limit defaults to 50, capped at 500 |

The response is `{ events, total, limit, offset }`.

**Organization > Audit Log** shows organization admins their organization's
trail. **System > Audit Log** shows system administrators the full trail, which
they can narrow to one organization. Paste a VM UUID into its VM filter, or select a VM
resource cell in the table, to send both resource predicates. Execution rows
show argv, outcome, exit code, phase, reason, correlation, and correction
metadata; missing or malformed metadata renders as unavailable.

## Label history

Labels are for access decisions, so each one that is added, changed, or removed
is kept with its old and new value, the time, and who did it. Annotations have
no history.

- `GET /api/label-changes` — `platform:readAuditEvents`; every organization.
- `GET /api/organizations/:organizationID/label-changes` — organization admins;
  resources that were in that organization at the time.

```
GET /api/organizations/<id>/label-changes?resourceType=virtual_machine&resourceID=<id>&to=2026-07-01T00:00:00Z
```

Both return newest-first pages of `{ items, total, limit, offset }`, and filter
by `resourceType`, `resourceID`, `key`, `from`, and `to`. An added label has no
`oldValue`, and a removed one no `newValue`. To get the labels a resource had at
some time, ask for the changes up to then and apply them oldest first. Times in
responses are whole seconds, and a `to` without a fraction includes its whole
second.

The history is independent of the `AUDIT_*` settings: it is written with the
change itself, never swept, and kept after the resource is deleted. Labels that
were there before an upgrade added the history appear as added by `system` at
the time of the upgrade.

## Retention

Set `AUDIT_RETENTION_DAYS` to bound the `database` backend: an hourly sweep
deletes `audit_events` rows older than the cutoff (the first pass runs at
boot). With multiple control-plane replicas, a Valkey lock makes the sweep a
cluster singleton, so only one replica prunes per interval.

Retention is off by default: with `AUDIT_RETENTION_DAYS` unset, events are kept
forever and the table grows without bound. The sweep only prunes the database;
events shipped to `log`, `loki`, or `webhook` follow that system's retention.
For long-lived audit trails, ship events externally and set a retention window
that covers your local query needs.
