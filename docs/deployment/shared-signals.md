# Shared Signals (SSF)

Strato can act as a [Shared Signals Framework](https://openid.net/specs/openid-sharedsignals-framework-1_0.html) *receiver*: an organization subscribes to CAEP/RISC security events from an external transmitter (typically an identity provider), and Strato responds by revoking sessions, deactivating API keys, or disabling accounts. This page covers how streams work, which signals Strato acts on, and how to configure the receiver.

## How it works

Each organization configures one or more **SSF streams**. A stream points at a transmitter's base URL (discovery runs against `<url>/.well-known/ssf-configuration`) and uses one delivery method:

- **Push (RFC 8935)** — the transmitter POSTs Security Event Tokens (SETs) to `https://<strato>/ssf/events/<stream-id>`, authenticated with a per-stream bearer token that Strato generates at registration. The token is stored hashed and shown once.
- **Poll (RFC 8936)** — Strato drains the transmitter's poll endpoint every `SSF_POLL_INTERVAL_SECONDS`. One replica polls per interval.

Strato verifies each inbound SET's signature against the transmitter's JWKS and validates its issuer and audience before acting.

## Signal responses

A stream can act on current members provisioned by its own SCIM directory or created through one of its OIDC providers. Local accounts, system admins and accounts with unknown ownership are excluded. Supported subject formats are `email`, `iss_sub` (through the user's OIDC link), `opaque` (the Strato user id), and the `aliases` and `complex` wrappers.

| Event | Action |
| --- | --- |
| CAEP `session-revoked`, RISC `sessions-revoked` | Revoke all of the user's sessions |
| RISC `account-credential-change-required` | Revoke all of the user's sessions |
| RISC `credential-compromise` | Revoke sessions and deactivate the user's API keys |
| RISC `account-disabled`, `account-purged` | Disable the account and revoke sessions |
| RISC `account-enabled` | Re-enable the account if SCIM still marks it active |
| SSF `verification` | Mark the stream verified |
| SSF `stream-updated` | Audited, no action |
| Anything else | Audited, no action |

Purge events never delete data. Every received event and applied action is recorded in the [audit log](./audit-logging.md) (`ssf.*` event types).

### Session revocation

Revocation ends browser and CLI sessions in one transaction. Strato marks every active CLI session as revoked so both access and refresh tokens stop working.

Browser revocation is epoch-based. Each user carries a `session_epoch`, stamped into the session at login. A signal bumps the epoch; every request from a session with an older stamp is rejected (`401`) and the session destroyed. A session with no stamp counts as epoch 0. Disabled accounts are rejected (`403`) for both session and API-key authentication.

## API

Management endpoints are organization-scoped. Reads decide `ssf:read` and mutations `ssf:manage` on the organization. The `admin` role carries both; a policy can allow either on its own.

```
GET/POST           /api/organizations/:organizationID/ssf-streams
GET/PUT/DELETE     /api/organizations/:organizationID/ssf-streams/:streamID
POST               /api/organizations/:organizationID/ssf-streams/:streamID/register
POST               /api/organizations/:organizationID/ssf-streams/:streamID/verify
GET                /api/organizations/:organizationID/ssf-streams/:streamID/status
POST               /api/organizations/:organizationID/ssf-streams/:streamID/poll
```

To set up a stream:

1. Create it with the transmitter's URL, an optional management-API bearer token, and the delivery method.
2. Call `register`. This creates the stream at the transmitter. For push streams the response includes the inbound bearer token (`pushToken`) exactly once; Strato passes it to the transmitter in the stream's `authorization_header`.
3. Call `verify` to request a verification event, and check `status`.

## Configuration

| Variable | Purpose | Default |
| --- | --- | --- |
| `SSF_CALLBACK_BASE_URL` | Public base URL for push delivery endpoints | `WEBAUTHN_RELYING_PARTY_ORIGIN` |
| `SSF_POLL_INTERVAL_SECONDS` | Poll sweep cadence | `60` |
| `SSF_POLL_ENABLED` | Turn the poll sweep on or off | on |
| `SSF_TRANSMITTER_ALLOWED_HOSTS` | Exact transmitter hosts allowed | OIDC discovery allow-list |
| `SSF_TRANSMITTER_ALLOWED_SUFFIXES` | Transmitter domain suffixes allowed | OIDC discovery allow-list |

Discovery, stream management, verification, key retrieval and polling require HTTPS and an allowed host. Include every host advertised by the transmitter in the allow-list. Each request uses the outbound address guard, which pins approved addresses in production and blocks redirects. Streams drive server-side HTTP requests (discovery, stream management, polling), so an unrestricted host would let an org admin point the control plane at internal or metadata services. The defaults are the same well-known IdP hosts and suffixes as `OIDC_DISCOVERY_ALLOWED_HOSTS` / `OIDC_DISCOVERY_ALLOWED_SUFFIXES`. Add the host of a self-hosted transmitter.
