# API Reference

The Strato control plane exposes a JSON HTTP API described by a **spec-first**
OpenAPI 3.0 document. The document is authored in
[`control-plane/Sources/App/openapi.yaml`](https://github.com/samcat116/strato/blob/main/control-plane/Sources/App/openapi.yaml),
consumed at build time by
[swift-openapi-generator](https://github.com/apple/swift-openapi-generator), and
served by every running control plane. This page covers where to find the
document, the conventions every endpoint shares, and the code generated from
it.

## Live endpoints

A running control plane serves:

- **`GET /api/openapi.yaml`** — the OpenAPI document itself.
- **`GET /api/docs`** — an interactive Swagger UI viewer rendered from that
  document.

Both are reachable without authentication. Point any OpenAPI-aware client
(code generators, Postman/Insomnia, `openapi-generator`) at
`https://<your-control-plane>/api/openapi.yaml`.

## Conventions

### Authentication

Every operation requires authentication unless the spec marks it public. These
schemes are accepted:

- **CLI login** — `strato login` signs in through a browser, and
  [`strato api <path>`](./guide/cli.md#call-any-api-path) sends any request with
  it. The best choice for scripts that a person runs. Other clients can use the
  same [device login](./architecture/iam.md#cli-logins-bound-to-a-key). Its token
  goes with a signature (`Authorization: DPoP <token>` and a `DPoP` header) if the
  client showed a key, and otherwise as a bearer token.
- **Service account CI login** — `strato login --service-account <id>` exchanges
  an outside OIDC token for a one-hour Strato access token bound to the CLI's
  key. See [CI sign-in](./guide/cli.md#sign-in-from-ci-as-a-service-account).
- **API key** (`Authorization: Bearer <key>`) — mint one with
  `POST /api/api-keys`. A key acts on behalf of its owner and may carry a
  **restriction**: an action list (`vm:read`, `vm:*`, `*`) and optionally one
  node it may act at or below. The effective permission is the owner's
  policies intersected with the restriction, so a restriction can only
  subtract. Deployments with `SPIFFE_JWT_SVID_AUTH_ENABLED` also accept a
  SPIFFE JWT-SVID on this header.
- **Session cookie** (`vapor-session`, over HTTPS `__Host-vapor-session`) — set after a WebAuthn/passkey login.

Per-object access is enforced by the built-in [IAM system](./architecture/iam.md),
an in-process Cedar policy evaluator. The same evaluator applies a credential's
restriction, so every refusal appears in the decision log. An
authenticated but unauthorized caller receives `403`.

### Pagination

List endpoints page by default. The `limit` (default 50, max 500) and `offset`
(default 0) query parameters select the slice. The response is an envelope:
`items` (the slice), `total` (the count after authorization filtering), and the
`limit` and `offset` that were applied. Non-integer values and a negative
`offset` are rejected with `400`.

### Mistakes in a request

A filter with a value that can't be right, such as a `project_id` that isn't a
UUID, is a `400` that names the parameter. It is never dropped, because the list
would then hold everything. The same goes for an empty value, and for an
empty `revision`.

Creating or changing an API key refuses fields that it doesn't know. A
misspelled `restriction` would otherwise create a key without one. Other
endpoints ignore unknown fields.

Text can't contain a NUL character (`\u0000`), anywhere. A method that a path
doesn't have is a `405`, and its `Allow` header lists the ones it has.

### Finding resources by label

Lists of resources that carry [labels and annotations](./architecture/iam.md)
take the `filter` query parameter:

| Filter | Keeps resources |
|---|---|
| `label:<key>=<value>` | whose label has this value |
| `label:<key>` | that have the label, whatever its value |
| `!label:<key>` | that don't have the label |

The same forms work with `annotation:`. Repeat the parameter to combine up to 20
filters; all of them have to match. The first `=` ends the key, and the rest is
the value, exactly as stored; nothing after the `=` means an empty value. In a
key, write `=` as `\=` and a backslash as `\\`. For example, production VMs
without an owner:

```bash
curl -G https://strato.example.com/api/vms \
  -H "Authorization: Bearer $STRATO_TOKEN" \
  --data-urlencode 'filter=label:tier=prod' \
  --data-urlencode 'filter=!annotation:owner'
```

Filters look at the resource's own labels and annotations. Nothing is inherited,
so a project's labels don't match the VMs in it. `total` counts what matches, and
a filter never shows a resource that the caller can't read. Anything that isn't
one of these forms is rejected with `400`.

### Idempotency

VM, sandbox and volume lifecycle mutations, VM commands and floating IP
allocation accept an `Idempotency-Key` header (1–255 characters) so a retry
returns the first outcome instead of repeating the mutation. Keys are scoped to the caller and kept for 24 hours; reusing a
key with a different method, path or body returns `422`. Every other mutation
rejects the header with `400`. The spec marks supported operations with the
`IdempotencyKey` parameter; the full list is in
[mutation idempotency](./architecture/idempotency.md).

### Input size limits

The `name` and `description` of every **workload and hierarchy resource** — VMs,
volumes, sandboxes, images, snapshots, networks, security groups, projects,
organizations, folders, groups, and quotas — is bounded, and a value past its
ceiling is a `400` naming the field. Two ceilings cover that surface:

- **128 characters** for a `name` — and for anything else that behaves like one
  (a quota's `environment`, a project's environment labels). Names are trimmed
  of surrounding whitespace before they are measured and stored, and a name that
  is empty after the trim is rejected rather than accepted as blank.
- **4096 characters** for free text — every `description`, plus `cmdline`,
  an image's `defaultCmdline`, and `sshPublicKey`.

Fields with a grammar of their own keep it and are stricter: `userData` is
capped at 64 KiB and must open with a cloud-init header, a network's
`domainName` must be a sequence of RFC 1123 labels, and `sshPublicKey` must be a
single `<type> <base64 key> [comment]` line whose blob carries the same
algorithm name as its prefix. List inputs are bounded by cardinality too —
notably `securityGroupIds`, which is held to the same five-per-interface cap at
create that the attach endpoint enforces.

For Firecracker VMs, `userData` is delivered through MMDS rather than a seed
disk. Creation requires instance metadata and at least one selected network
with metadata, DHCP and an IPv4 subnet. Delivery does not install a guest consumer: the
operator-provided rootfs must include cloud-init's `Ec2` datasource and the
kernel command line must not disable cloud-init.

**DNS zones and records** are bounded on the same terms, at their own grammar's
ceiling. A zone's `name` and a record's `name` may be **253 characters**,
RFC 1035's limit for a domain name in text form, rather than the 128 above. A zone's
`description` takes the 4096 free-text ceiling. A record's `value` is bounded by
its type: an address for `A`/`AAAA`, a domain name for `CNAME`/`PTR`, 255 bytes
for `TXT`, and `priority weight port target` for `SRV`. A zone also holds at
most 1000 authored records.

Characters are counted the way Postgres counts them, and the same ceilings are
enforced by `CHECK` constraints on the columns, so the API and the database
reject exactly the same values.

Resources outside that set — security-group rules, sites,
floating-IP pools, webhook subscriptions, policies,
API keys, registry pull secrets, OIDC providers, and users — carry no
per-field ceilings. A collected request body is capped at **1 MiB**, which
bounds them all. The image-upload, artifact-upload and snapshot-transfer routes
stream instead of collecting and carry their own, much larger limits.

### Project scoping

Every project-scoped create names the project it lands in. `projectId` is
**required** on `POST /api/vms`, `/api/sandboxes`, `/api/volumes`,
`/api/networks`, `/api/security-groups`, `/api/floating-ips` and
`/api/dns-zones`; omitting it is a `400` reading
`projectId is required — name the project to <verb> <kind> in.`

**There is no default project.** A new organization is provisioned with a first
project named "Default Project", but nothing resolves a project by that name:
rename it freely.

### Asynchronous mutations

VM, sandbox, volume and snapshot mutations (create/start/stop/restart/delete,
VM pause/resume/resize, volume attach/detach/resize, snapshot capture/delete/
export, and restore) are **asynchronous**. Each persists its desired-state
change plus an append-only audit record in one transaction and returns
`202 Accepted` with `{resource, targetGeneration, mutationId}`. Refetch the
resource and read its `conditions` (below), or poll
`GET /api/operations/{mutationId}` for the verdict of that one mutation. Two
verdicts are only there: a **delete**'s, whose success is the resource's absence,
and a **failure** the resource has already recovered from.

There is **no** "an operation is already pending" `409`: desired state is
level-triggered, so overlapping mutations are safe and the last one written is
the one the agent converges on. Restart and restore are counted (a monotonic
nonce on the resource's desired entry), so they overlap safely too. The
exception is delete: once a delete is accepted, any other mutation of that
resource returns `409`.

Responses carry a **`conditions`** block, which is how a mutation is followed:

```json
"conditions": {
  "converged": false,
  "targetGeneration": 14,
  "observedGeneration": 12,
  "phase": "downloading image",
  "degraded": {
    "reason": "image download failed",
    "sinceGeneration": 13,
    "lastErrorAt": "2026-08-09T04:12:30Z"
  }
}
```

- `converged` is true once the owning agent has confirmed `targetGeneration`,
  what it observes satisfies the desired state, and no attempt at that
  generation failed.
- A mutation is **done** when `observedGeneration` reaches the
  `targetGeneration` its `202` returned and `converged` is true.
- It **failed** when `degraded.sinceGeneration` equals that generation. The two
  are mutually exclusive: a `degraded` naming `targetGeneration` always comes
  with `converged: false`.
- `phase` reports what the agent is doing.
- `degraded` can name an older generation than `targetGeneration` while a
  retry is in flight; that is the one case where a converged resource carries
  it.
- VM and sandbox failures also report `lastErrorAt`, the first time that
  error/generation pair was observed. Repeated heartbeats leave it stable and
  a successful convergence clears it.

The block is derived on read from the resource's generation counters and the
progress its agent reports.

A failure does not stay in `conditions`. The control plane gives up what the
failed mutation asked for, at a new generation, and `degraded` disappears as soon
as the agent has applied that, often within a second. The resource then reads as
converged past the `targetGeneration` you were handed, which looks like a
success. `GET /api/operations/{mutationId}` keeps answering `failed`, with the
reason, so ask it when you need to know how a mutation ended. Every other
operation is synthesized from the audit record and these same conditions.

Image mutations are synchronous at the API layer: they return the resource
immediately (often in a transitional status such as `pending` or `creating`)
and converge in the background.

### Errors

Errors use a single envelope — a JSON object with a boolean `error` flag and a
human-readable `reason`.

## Scope

The document describes the **whole** JSON API: virtual machines, operations,
sandboxes and snapshots, images and artifacts, volumes, networks and floating
IPs, log queries, users and authentication, API keys, organizations, folders and
groups, projects and members, quotas, agents, sites, workload identity, IAM and
audit, and the identity-provider surfaces (OIDC, SCIM, and Shared Signals).

A CI route-drift test (`AppPlatformTests/OpenAPISpecDriftTests`) boots the app and
enforces both directions: no registered route may go undocumented, and no
operation may describe a route that does not exist. There is no quarantine list
— adding a route without documenting it fails the build.

WebSocket upgrades (the agent channel, VM consoles, and VM/sandbox guest-exec
attach routes) are intentionally **not** modeled as OpenAPI operations, since
OpenAPI 3.0 cannot express a protocol upgrade. The sandbox guest-exec POST that
mints an attach session is modeled normally so generated clients can use its
shared request and response schemas.

## Generated code

The spec is not just documentation — three consumers are generated from it, so a
change to `openapi.yaml` propagates instead of drifting.

### Server handlers

Most surfaces are hand-written Vapor controllers. A surface can instead be
served by handlers that swift-openapi-generator generates.
`openapi-generator-config.yaml` carries a `filter.operations` list naming those
operations; the generator emits `APIProtocol` from exactly them, so the
compiler forces the implementing type to serve them all with the spec's
parameter and body types. **Projects** (`ProjectsAPIService`) is the only
generated surface.

Migrating a surface means: port its controller to a type conforming to
`APIProtocol`, list its operations in the generator config, delete the
controller, and drop its registration from `routes.swift`. Handlers reach the
Vapor `Request` — database, authenticated user, logger — through a task local
published by `OpenAPIRequestInjectionMiddleware`, which also unwraps the
runtime's `ServerError` so a thrown `Abort` still renders the standard error
envelope.

`OpenAPISpecDriftTests` also asserts, for generated surfaces, that the
generated transport registered exactly the filtered operations, on the spec's
own paths and methods, and that no hand-written route shadows them.

### Swift client

[`clients/swift`](https://github.com/samcat116/strato/tree/main/clients/swift)
is a standalone SwiftPM package (`StratoAPIClient`) generating a client for the
**whole** API, plus a `BearerTokenMiddleware` for API-key auth. Its
`openapi.yaml` is a symlink to the control plane's, so there is one spec in the
repository and no sync step:

```swift
let client = Client(
    serverURL: URL(string: "https://strato.example.com")!,
    transport: AsyncHTTPClientTransport(),
    middlewares: [BearerTokenMiddleware(token: apiKey)]
)
let projects = try await client.listProjects().ok.body.json
```

### TypeScript types

The frontend generates `control-plane/web/src/types/openapi.ts` from the same
document with [openapi-typescript](https://openapi-ts.dev): run
`bun run generate:api-types` in `control-plane/web`. The generated file is
checked in, and CI fails if regenerating changes it.

`src/types/api.ts` holds the types the UI imports. New types there should alias
the generated schemas (`components["schemas"]["ProjectSummary"]`), as the
projects API module does, instead of restating a shape by hand.

### SCIM

The SCIM 2.0 data plane is registered in Vapor as a catch-all and dispatched
internally by SwiftSCIM's request processor. The spec describes the concrete
resource endpoints that processor serves — `/Users`, `/Groups`,
`/ServiceProviderConfig`, `/ResourceTypes`, `/Schemas` — so that generated
clients can call them, and the drift test matches those operations against the
catch-all registration.

SCIM requests authenticate with an org-scoped `scim_` bearer token rather than a
user session, and return RFC 7644 errors rather than the envelope above.
