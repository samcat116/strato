# ADR 0022: Sandbox previews have their own origin and always need sign-in

- **Status**: Accepted
- **Date**: 2026-12-24
- **Scope**: STR-318 (issue #1336), reaching a port inside a running sandbox over HTTPS
- **Affects**: the control plane's listeners, `SANDBOX_PREVIEW_ORIGIN`, the bundled proxy, the Helm chart

## Context

People and tests need to see what a coding agent has built inside a sandbox. The
sandbox has no address that can be reached from outside, so the control plane
passes the traffic on. What it passes on is written by whoever, or whatever,
works in the sandbox, and a browser runs it.

STR-318 proposed `https://<sandbox-id>.sandboxes.<domain>`, authorized as exec
is. It left open whether ports must be declared, whether previews can be public,
and what happens with several replicas. Some deployments have one host name and
cannot get a wildcard certificate: Tailscale issues one for a machine's name
only.

## Decision

**Previews never share Strato's origin.** They have a listener of their own that
does not serve the API. A path such as `/preview/<id>/` on Strato's host would
let any page in a sandbox act as the person who looks at it.

**Each port of each sandbox has a host name**, `<port>-<sandbox-id>.<domain>`,
and so an origin. One label for both keeps a single wildcard certificate enough.
`SANDBOX_PREVIEW_ORIGIN` accepts nothing but a wildcard. Without one there are no
previews in the browser.

**Any port can be opened, without declaring it.** `sandbox:exec` is what it
takes, for the same reason as in STR-318's first half: whoever can run commands
in a sandbox can reach its ports already. Declaring ports would add a step and
protect nothing.

**There are no public previews.** A visitor gets in with a sealed ticket from the
API, which becomes a cookie for that preview only. Permission is checked again
while the preview is used, and so is the sign-in that opened it: a preview ends
with the browser session, API key, CLI session or workload registration behind it. A link that works without an account would be a new
way to publish things from inside a private cloud, and deserves a decision of
its own.

**The server sees a request to `localhost`.** Development servers check the host
name to protect against DNS rebinding, and refuse a preview's. Rewriting `Host`
and `Origin` makes them work unchanged. Strato's cookies and the visitor's
identity are removed.

**Strato checks where requests come from.** Host names under one domain are the
same *site* to a browser, so `SameSite` cookies do not protect Strato from a
preview there. Requests with a session cookie that change something or open a
WebSocket must come from Strato's own pages.

## Consequences

- A preview needs setup: wildcard DNS, a certificate and a route. Until then, and
  where a deployment has a single host name, `strato sandbox forward` covers the
  same need from a terminal.
- A page on a sibling host name can still *set* cookies for the shared parent
  domain, and so sign a visitor out of Strato or into another account. A
  separate domain for previews prevents it.
- Every request is one connection into the sandbox. That costs a round trip to
  the agent, and removes any doubt about where a response ends.
- Like exec, a preview needs the replica that holds the agent's connection.

## Alternatives considered

- **A path on Strato's own host.** One origin for untrusted pages and the API.
- **One address for all previews**, on another port of the one host name, with a
  cookie that says which preview it shows. A page that stays open while its
  visitor opens another sandbox could use that sandbox's preview as the visitor:
  both have one origin, so nothing in a request tells them apart.
- **A port for each preview** on the one host name. It keeps the origins apart,
  but needs a TLS listener for every port, and cookies ignore ports.
- **A sandboxed iframe** or a `Content-Security-Policy: sandbox` response. It
  gives pages no usable origin, which breaks storage, cookies and most
  development servers' reload sockets.
- **A network address for the sandbox** with a floating IP or load balancer. It
  has no sign-in, needs a network interface, and spends an address on a server
  that runs for minutes.
- **Tickets alone, without a cookie.** Every link on a page would lose the ticket.
