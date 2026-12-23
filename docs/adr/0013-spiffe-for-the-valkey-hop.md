# ADR 0013: Authenticate the control plane to Valkey with SPIFFE, through Envoy

- **Status**: Proposed
- **Date**: 2026-12-23
- **Deciders**: Sam Schmitt
- **Scope**: STR-14 (issue #494), the first internal dependency to use a SPIFFE identity
- **Affects**: nothing yet. When rolled out: the Compose `valkey` and `envoy` services and SPIRE bootstrap

## Context

Agents reach the control plane with SPIFFE identities over mTLS. The control
plane reaches its own dependencies with passwords. STR-14 asks for one of those
hops, in one topology, to get a certificate-to-service authorization contract
that is supported, tested and safe to roll out later.

A certificate from the right CA is not enough. Every workload in the platform
trust domain has one. Each side has to check for one exact SPIFFE ID, which an
X.509 SVID carries as a URI SAN.

| Hop | Today | Can the dependency authorize an exact SPIFFE ID? |
| --- | --- | --- |
| Control plane to Valkey | Password, plaintext. The client code has no TLS option | Yes, from 9.1: [`tls-auth-clients-user URI`](https://github.com/valkey-io/valkey/blob/9.1.5/valkey.conf) logs a client in as the ACL user named by its URI SAN. 8.x has no certificate login, and 9.0 matches only the CN. Compose pins 8.0 |
| Control plane to PostgreSQL | Password, with verified TLS available (`DATABASE_TLS`) | No. [`clientname`](https://www.postgresql.org/docs/19/auth-pg-hba-conf.html) accepts only `CN` or `DN`, up to and including PostgreSQL 19 |
| Frontend and nginx to control plane | Plaintext on the Compose network | Envoy could check it, but it would identify the proxy. Users still authenticate themselves through it, so it removes no credential |

## Decision

The first hop is **control plane to Valkey, in single-host Compose**. It has the
weakest protection today and carries browser sessions, and Valkey can enforce
the identity itself.

```text
control plane ── plaintext, 127.0.0.1:6380 ──▶ Envoy sidecar ── mTLS ──▶ valkey:6390
                 (shared network namespace)
```

| | Contract |
| --- | --- |
| Issuer | The deployment's SPIRE server, trust domain `strato.local`. Organization trust domains are not trusted on this hop |
| Client | `spiffe://strato.local/control-plane`, the SVID Envoy already holds |
| Server | `spiffe://strato.local/valkey`, a new registration entry |
| Valkey checks | The chain against the platform bundle only, then logs in the ACL user whose name equals the URI SAN. That user has no password and no `@admin` or `@dangerous` commands |
| Envoy checks | The chain against the platform bundle, and a URI SAN of exactly `spiffe://strato.local/valkey` |

### Why Envoy and not the Swift client

Envoy already runs in the control plane's network namespace, holds this
identity, and gets new certificates and CA bundles pushed by SPIRE. The control
plane only changes `VALKEY_HOST` and `VALKEY_PORT`.

valkey-swift 1.6.0 can do TLS with a client certificate but falls short twice.
It builds its TLS context once and keeps it (`SSLContextCache`), so a client
would go on using its first trust bundle and miss a CA rotation. And the hook
that would let us pin a SPIFFE ID with `SPIFFEPeerVerifier` (`customHandler`) is
not public. Revisit this if both change upstream.

The cost is that Valkey now also depends on Envoy and on the SPIRE agent.

## Evidence

[`deploy/compose/tests/valkey-spiffe/run.sh`](https://github.com/samcat116/strato/tree/main/deploy/compose/tests/valkey-spiffe)
runs this matrix on SPIRE 1.9.6, Envoy 1.40.2 and Valkey 9.1.5, with
certificates that live 40 seconds and a CA that lives 2 minutes.

| Case | Result |
| --- | --- |
| Correct identity | Logged in as `spiffe://strato.local/control-plane`; `CONFIG` and `FLUSHALL` are refused |
| No client certificate | Handshake fails |
| Other trust domain, or our SPIFFE ID signed by another CA | Handshake fails |
| Expired certificate | Handshake fails |
| Platform CA, wrong SPIFFE ID | Connects, but is not logged in: commands get `NOAUTH` |
| Server is another platform workload | Envoy refuses it (`fail_verify_san`) |
| Key exchange | Hybrid post-quantum (`X25519MLKEM768`), because the config names it: before 1.40, Envoy does not offer it to upstreams by default |
| Certificate and CA rotation | No failed connection, and a connection held throughout stays open |
| SPIRE agent stopped | Works until the certificates expire, then new connections fail; recovers when the agent returns |
| ACL user deleted | New connections get `NOAUTH`, and open ones are closed |
| Password listener on 6379 | Unchanged |

The published control-plane image was also booted once on the full Compose stack
with this hop in place and no code changes. That was a manual run, and the lab
does not repeat it. It reported ready, with every control-plane connection
logged in under its SPIFFE ID.

### Traps the lab found

- **Keep the password on Valkey's default user.** A caller with a valid
  certificate and an unknown SPIFFE ID stays on the default user. Without a
  password there, it gets full access.
- **Unset `VALKEY_PASSWORD` on the control plane.** Sending it logs the
  connection in as the default user and discards the SPIFFE identity.
- **Do not select Valkey by `unix:uid:999`.** The Valkey and control-plane
  images both run as uid 999. The SVID writer needs a uid of its own.
- **Set Envoy's maximum TLS version.** Its client side stops at TLS 1.2 by
  default, so a 1.3 minimum alone leaves no version to offer.
- **Turn off Valkey's TLS session cache.** OpenSSL does not check the client
  certificate again on a resumed session. This one is from OpenSSL's design; the
  lab turns the cache off and does not test it on.

## Failure behavior

- **Expiry stops new connections, not open ones.** Neither side checks again
  after the handshake. To cut off a live client, delete its ACL user.
- **A SPIRE outage has a deadline.** With 1 hour SVIDs renewed at half life,
  new Valkey connections start failing 30 to 60 minutes into an outage. In a
  longer one the SPIRE agent's own certificate expires too, and it can't attest
  again because its join token works only once. `docker compose up -d` mints a
  new token and recovers it; restarting the container or the host does not.
  Agent mTLS on `:8443` has the same limit today, tracked in STR-424.
- **There is no automatic fallback to the password.** That would let anyone who
  can break the TLS path choose the weaker one. Falling back is an operator
  changing the endpoint back.
- **Readiness needs no new states.** With Envoy stopped, `/health/ready`
  answered `200` with `session-store` degraded, as for any outage of a shared
  Valkey. A separate session endpoint would fail readiness. The error is a
  timeout, so the cause has to be read from Envoy's `cluster.valkey.ssl` stats.
- **Startup order is safe.** The control plane starts before Envoy, and its boot
  check waited about 45 seconds without Envoy and then passed.

## Rollout plan

Each step is its own change, and this ADR activates none of them.

1. **Upgrade Compose to Valkey 9.1**, password only. 9.1 reads 8.0's data, but
   8.0 will not start on data that 9.1 has saved. Rolling back means emptying
   the volume, which signs everyone out.
2. **Add the SPIFFE listener as an opt-in overlay**: the Valkey registration
   entry, the SVID writer, port 6390, the ACL user and Envoy's outbound
   listener. Both listeners run, and the control plane stays on the password.
3. **Move the control plane over** by changing its endpoint, for deployments
   that opt in. Rolling back is changing it back.
4. **Consider making it the default**, and separately closing the password
   listener. Both need their own approval.

Before step 3, run the lab, then on a full Compose stack check sign-in, a
console session, and `redeploy.sh`. STR-424 should be fixed first: after this
step, the same outage would also cut the control plane off from Valkey.

Helm is a separate piece of work: its bundled Valkey comes from Bitnami's Redis
chart, whose TLS and ACL settings were not looked at here. PostgreSQL waits for
URI SAN matching, which has been
[proposed](https://www.postgresql.org/message-id/CA%2BVUV5rM%2BcP6r3-U3f9fre%3Dw2_ewuQQpmft9u%2BZ4j_KNfCJ8fg%40mail.gmail.com)
but not released.
