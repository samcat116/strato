# Sandbox Previews

A preview shows what listens on a port inside a sandbox at a web address, over
HTTPS and behind sign-in. **Open Port** on a sandbox's page leads there. It
works for anyone who may run commands in the sandbox (`sandbox:exec`), for any
TCP port that speaks HTTP, and for WebSockets.

Without the setup on this page, ports are still within reach through
`strato sandbox forward`.

## Choose an address

Set `SANDBOX_PREVIEW_ORIGIN` (Helm: `strato.sandboxPreviews.origin`) to a
wildcard such as `https://*.previews.example.com`. It needs a wildcard DNS
record and a wildcard certificate. Every port of every sandbox then has a host
name of its own, which is what keeps previews apart in a browser.

Where only one host name has a certificate, as with Tailscale Serve, there are
no previews in the browser. Use `strato sandbox forward` there.

::: tip Use a domain that Strato is not under
What runs in a sandbox is not trusted, and browsers relax some rules between
host names under one domain. Strato refuses requests that pages at other
addresses make with your session, wherever they are. With
`previews.example.net` for a Strato at `strato.example.com`, the browser keeps
them apart as well.
:::

The control plane serves previews on a port of their own, `SANDBOX_PREVIEW_PORT`
(8090), which never serves Strato's API. Something in front of it has to add
TLS and pass on the `Host` header unchanged.

## Docker Compose

`setup.sh` sets `http://*.localhost` for an install on `localhost`. It needs
nothing else, in browsers that send every name under `localhost` to your own
machine, as Chrome and Firefox do.

With a domain, send preview host names where you send Strato's own. The bundled
proxy recognizes them:

1. Point `*.previews.example.com` at the host.
2. Let whatever terminates TLS for Strato do so for `*.previews.example.com`
   too, and pass both to the proxy's `HTTP_PORT`.
3. Set `SANDBOX_PREVIEW_ORIGIN=https://*.previews.example.com` in `.env`, then
   run `docker compose up -d`.

## Kubernetes

```yaml
strato:
  sandboxPreviews:
    origin: https://*.previews.example.com
```

With `gateway.enabled`, the chart routes the wildcard to the control plane. With
`gateway.create` it also adds the listener, which takes the wildcard certificate
from the Secret `<fullname>-previews-tls` (`gateway.tls.previewsSecretName`).
On a Gateway of your own, add a listener named `previews-https`
(`gateway.listeners.previews`).

Without the Gateway, route to port 8090 of the control-plane Service.

A preview needs the replica that the sandbox's agent is connected to, as exec
does. With several replicas, some requests are answered with "not connected to
this control-plane replica".

## Use from a program

```bash
curl -X POST -H "Authorization: Bearer $STRATO_API_KEY" \
  https://strato.example.com/api/sandboxes/$SANDBOX/ports/3000/preview
```

The answer has the preview's `origin` and a `token`. Send the token with each
request to the origin, in the `X-Strato-Preview-Token` header:

```bash
curl -H "X-Strato-Preview-Token: $TOKEN" "$ORIGIN/health"
```

## What the server in the sandbox sees

A request from a browser on the same machine: the `Host` is `localhost:<port>`,
and so is the `Origin` of the preview's own pages. Development servers are
configured for that, and many refuse other names. Redirects to
`localhost:<port>` lead back to the preview.

It never sees Strato's cookies, the visitor's address, or identity headers that
a proxy such as Tailscale adds.

A page that calls a server on another port of the sandbox has to do so through
its own server, for example with Vite's `server.proxy`. With
`strato sandbox forward`, both ports are on `localhost` and calls between them
work as they would without a sandbox.

## How long access lasts

A browser stays signed in to a preview for 12 hours, and a token works as long.
Signing out of Strato ends the previews that were opened from that browser, and
so does a sign-in that expires. Using a preview does not extend it.
Previews opened with a CLI access token or a workload's JWT-SVID end when that
token expires.

Strato checks the permission again as requests come in, so a preview closes
within 15 seconds when its visitor loses the permission, is disabled or has
their sessions revoked, or when the API key or workload registration that asked
for it is removed.
Connections that are already open, such as WebSockets, are cut within 30 seconds.

There are no public previews: everyone needs an account and the permission.

## When it doesn't work

| What you see | Why |
| --- | --- |
| "Nothing is listening on port 3000 yet" | No server in the sandbox accepts connections on that port. The page tries again by itself |
| "Not a preview address" | The proxy changed the `Host` header, or `SANDBOX_PREVIEW_ORIGIN` is not the address in the browser |
| "Your browser came straight back from the preview" | The browser refuses the cookie. The address in the browser and `SANDBOX_PREVIEW_ORIGIN` differ in `http` and `https`, or the browser blocks all cookies |
| "needs an update before it can connect to sandbox ports" | The sandbox's agent does not support sandbox ports. Upgrade it |
| The control plane doesn't start and names `SANDBOX_PREVIEW_ORIGIN` | The value does not look like `https://*.previews.example.com` |
