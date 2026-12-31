# Rate Limiting

The control plane throttles inbound HTTP requests to blunt brute-force and
credential-stuffing attempts on the sign-in endpoints and to keep any one
client from exhausting the API. This page covers what is limited, the lockout
after repeated sign-in failures, where the counters live, and the settings.

The limiter runs after authentication, so it can count per user, and before
authorization and the controllers, so a throttled request does no real work.

## What gets limited

Fixed-window policies apply per identity:

| Policy | Default | Routes |
|---|---|---|
| **Auth** | 10 requests / 60s | `/auth/*` except `GET /auth/session`; `POST /api/users/register`; `/oauth/device_authorization` |
| **API** | 300 requests / 60s | Every other route, including `GET /auth/session`, `/oauth/token` and `/oauth/revoke` |
| **Outside OIDC exchange** | 60 per address, 20 per service account and address / 60s | Token exchanges at `/oauth/token`, on top of the API policy |

- `GET /auth/session` is a read, not a sign-in attempt: an anonymous page load
  returns `401` normally. Session probes neither trigger nor clear a lockout
  and stay available during one.
- `/oauth/token` is polled every few seconds during a device login, and
  enforces its own per-code interval with `slow_down`.

Never throttled here:

- Health probes (`/health`, `/health/*`) and WebSocket upgrades.
- The agent channel behind mTLS: the desired-state long-poll and volume
  snapshot exports. Every agent's request arrives from the same Envoy address,
  so one IP bucket would cover the whole fleet.
- Guest JWT-SVID and guest certificate requests from agents. Their controllers
  apply a separate limit per agent SPIFFE identity.

**Identity** is the authenticated user (`user:<uuid>`) when the request carries
a valid session or API key, otherwise the client IP (`ip:<addr>`). The client IP
is read from `X-Forwarded-For`, counting in from the right by the trusted-hop
count, and falls back to the socket peer. `X-Real-IP` is never consulted; see
[Configuration](#configuration).

## Exponential backoff on repeated auth failures

On top of the fixed window, an identity that keeps *failing* authentication
(`401` or `403` on an auth route) is locked out for a time that doubles with
each failure past a threshold: 2s, 4s, 8s, and so on, capped at 300s. A
successful authentication clears the failure state. Locked-out requests get a
`429` with a `Retry-After` header.

## Response headers

Responses on throttled routes carry these headers:

| Header | Meaning |
|---|---|
| `X-RateLimit-Limit` | The policy's ceiling for the window |
| `X-RateLimit-Remaining` | Requests left in the current window |
| `X-RateLimit-Reset` | Seconds until the window resets |
| `Retry-After` | Sent on `429` responses, for both the limit and the lockout |

A rejected request returns `429 Too Many Requests` with a JSON body
(`{ "error": true, "reason": ... }`). The outside OIDC exchange answers as OAuth
does, with `{ "error": "temporarily_unavailable", "error_description": ... }`.

## Storage backend

Counters live in Valkey, so every control-plane replica enforces the same
limit. They use the *coordination* endpoint (`VALKEY_HOST`), not the session
one; `SESSION_VALKEY_*` does not affect them. Without Valkey the limiter uses a
process-local counter, which is correct for one instance only: each of N
replicas would enforce its own limit.

If the backend errors, the limiter **fails open** and allows the request.
Backend calls have a two-second deadline of their own, so a stalled Valkey
connection cannot use up the request's HTTP deadline first.

Bearer credentials are authenticated before browser sessions, so an API key,
CLI token, or workload credential never creates a browser session. Requests
authenticated by cookie keep the session store's fail-closed behavior.

## Configuration

All limits are control-plane environment variables, read at startup. The
numeric ones must be greater than zero; an invalid value stops startup.

| Variable | Default | Meaning |
|---|---|---|
| `RATE_LIMIT_ENABLED` | on outside `.testing` | Master switch (`true`/`false`). |
| `RATE_LIMIT_AUTH_MAX` | `10` | Auth requests allowed per window. |
| `RATE_LIMIT_AUTH_WINDOW` | `60` | Auth window, seconds. |
| `RATE_LIMIT_API_MAX` | `300` | API requests allowed per window. |
| `RATE_LIMIT_API_WINDOW` | `60` | API window, seconds. |
| `RATE_LIMIT_OIDC_EXCHANGE_ADDRESS_MAX` | `60` | Outside OIDC token exchanges allowed per client address and window. |
| `RATE_LIMIT_OIDC_EXCHANGE_ACCOUNT_MAX` | `20` | Outside OIDC token exchanges allowed per account and client address and window. |
| `RATE_LIMIT_OIDC_EXCHANGE_WINDOW` | `60` | Outside OIDC token exchange window, seconds. |
| `RATE_LIMIT_FAILURE_THRESHOLD` | `5` | Consecutive auth failures tolerated before lockout. |
| `RATE_LIMIT_FAILURE_BASE_DELAY` | `2` | First lockout duration, seconds (doubles thereafter). |
| `RATE_LIMIT_FAILURE_MAX_DELAY` | `300` | Cap on the lockout duration, seconds. |
| `RATE_LIMIT_FAILURE_WINDOW` | `900` | How long a run of failures is remembered, seconds. |
| `RATE_LIMIT_TRUST_FORWARDED_FOR` | `true` | Trust `X-Forwarded-For` for the client IP. Disable if clients can reach the control plane directly and could spoof it. |
| `RATE_LIMIT_TRUSTED_PROXY_HOPS` | `1` | Number of trusted proxies in front of the control plane. The client is read that many entries in from the **right** of `X-Forwarded-For`. Use `2` when a TLS terminator sits in front of nginx (`setup.sh` sets this for HTTPS deployments). |

::: warning The last two variables describe the proxy chain, not just rate limiting
Despite the `RATE_LIMIT_` prefix, they also decide the client address recorded
in **audit events** (`sourceIP`) and as an API key's **`lastUsedIP`**. A hop
count that is too low attributes every request to your inner proxy, so all
clients share one bucket and one user's failed sign-ins can lock out the rest.
One that is too high lets a client forge its own address. `X-Real-IP` is never
consulted: behind a TLS terminator nginx sets it to the terminator's address,
which would collapse every client onto one value.
:::
