# Sandbox Previews

A preview shows what listens on a port inside a sandbox at a web address, over
HTTPS and behind sign-in. **Open Port** on a sandbox's page leads there. It
works for anyone who may run commands in the sandbox (`sandbox:exec`), for any
TCP port that speaks HTTP, and for WebSockets.

Without the setup on this page, ports are still within reach through
`strato sandbox forward`.

## Choose an address

Set `SANDBOX_PREVIEW_ORIGIN` (Helm: `strato.sandboxPreviews.origin`) to one of
two forms:

| | A host name for each preview | One address for all |
| --- | --- | --- |
| Example | `https://*.previews.example.com` | `https://strato.example.com:8444` |
| Needs | A wildcard DNS record and certificate | A free port on a host name you have |
| Several previews at once | Yes | One at a time in each browser |
| Previews are kept apart | By the browser, as different sites' pages are | No: they share cookies and storage |

Use the first form when you can. The second is for places where only one host
name has a certificate, such as Tailscale Serve.

::: warning One address does not separate sandboxes
To the browser, all previews at one address are the same site. A page of one
sandbox that is still open when you open a preview of another can send requests
to the second one, and read the answers, with your access. Strato itself stays
out of its reach. Close a preview's pages before you open the next, and use this
form only if you trust what runs in all the sandboxes you open.
:::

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

**With a wildcard.** The bundled proxy recognizes preview host names, so send
them where you send Strato's own:

1. Point `*.previews.example.com` at the host.
2. Let whatever terminates TLS for Strato do so for `*.previews.example.com`
   too, and pass both to the proxy's `HTTP_PORT`.
3. Set `SANDBOX_PREVIEW_ORIGIN=https://*.previews.example.com` in `.env`, then
   run `docker compose up -d`.

**With one address.** Publish the preview port on the host in
`docker-compose.override.yml`. It belongs to `control-plane-netns`, which owns
the control plane's network:

```yaml
services:
  control-plane-netns:
    ports:
      - "127.0.0.1:8090:8090"
```

Then set `SANDBOX_PREVIEW_ORIGIN=https://strato.example.com:8444`, run
`docker compose up -d`, and terminate TLS on port 8444 in front of
`127.0.0.1:8090`.

### Tailscale Serve

Tailscale gives each machine a certificate for its one name, and none for names
under it, so use one address:

```bash
tailscale serve --bg --https=8444 http://127.0.0.1:8090
```

with `SANDBOX_PREVIEW_ORIGIN=https://<machine>.<tailnet>.ts.net:8444`. Any free
port will do except 8443, which agents connect to.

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

It never sees Strato's cookies, the visitor's address, or the identity headers
that Tailscale adds.

A page that calls a server on another port of the sandbox has to do so through
its own server, for example with Vite's `server.proxy`. With
`strato sandbox forward`, both ports are on `localhost` and calls between them
work as they would without a sandbox.

## How long access lasts

A browser stays signed in to a preview for 12 hours, and a token works as long.
Previews opened with a CLI access token end when that token expires. Strato checks the permission again as requests come in, so a preview closes
within 15 seconds when its visitor loses the permission, is disabled or has
their sessions revoked, or when the API key that asked for it is revoked.
Connections that are already open, such as WebSockets, are cut within 30 seconds.

There are no public previews: everyone needs an account and the permission.

## When it doesn't work

| What you see | Why |
| --- | --- |
| "Nothing is listening on port 3000 yet" | No server in the sandbox accepts connections on that port. The page tries again by itself |
| "Not a preview address" | The proxy changed the `Host` header, or `SANDBOX_PREVIEW_ORIGIN` is not the address in the browser |
| "Your browser came straight back from the preview" | The browser refuses the cookie. The address in the browser and `SANDBOX_PREVIEW_ORIGIN` differ in `http` and `https`, or the browser blocks all cookies |
| "needs an update before it can connect to sandbox ports" | The agent is older than previews |
| The control plane doesn't start and names `SANDBOX_PREVIEW_ORIGIN` | The value is no origin, or it is Strato's own |
