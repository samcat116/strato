# Guest Identity Design

**Status: built, but not yet tested with a real control plane, key service and
guest together.** To run it, see the operator page,
[Guest Identity](/deployment/guest-identity). Certificates come from the control
plane and a key service ([Certificates](#certificates), STR-167 and STR-168), not
from SPIRE's delegated identity API as this page first proposed. Where the two
differ, that section is current. Serving them inside a guest is STR-169 to
STR-172. The node-side attestation mechanism has been proven against a real SPIRE
1.9.6 server and agent with a spike (`strato-agent spiffe-delegated-probe` — see
[What the spike proved](#what-the-spike-proved)). The **principal half for VMs**
is implemented: STR-55 gives every VM a `workload_registrations` row under
`spiffe://<trust-domain>/vm/<vm-id>` and publishes that ID through the instance
metadata service. STR-57 lets the hosting agent obtain a short-lived,
allowlisted **JWT-SVID** for that principal after the control plane verifies the
VM's current placement. STR-62 exposes that token to an IMDSv2-authenticated VM
at `GET /strato/v1/identity?audience=<audience>`; the agent enforces the
published audience policy and caches each `(VM, audience)` token through its
half-life. That is not the X.509 SVID, key, bundle, or standard Workload API path
this proposal designs. STR-166 gives every sandbox the same registration, under
`spiffe://<trust-domain>/sandbox/<sandbox-id>`, and STR-173 makes a forked
sandbox a new principal with a registration of its own. Issue
[#496](https://github.com/samcat116/strato/issues/496) (STR-16) is the umbrella.

## What this is

Strato already runs a SPIRE agent on every hypervisor node, but only for one
workload: strato-agent itself, which presents its X.509 SVID to authenticate the
control-plane WebSocket. The identity infrastructure is on every node in the
fleet and serves exactly one process per node.

The proposal is to point that infrastructure at the workloads Strato hosts.
A customer's VMs and sandboxes get their own SVIDs — rotating, bundle-backed,
delivered through a standard SPIFFE Workload API socket inside the guest — for
**their** service-to-service mTLS. Not Strato consuming SPIFFE, but Strato *being*
the SPIFFE provider for what it runs.

That is a product surface, not internal plumbing. The distinction that matters
to a customer is between "we hand you a certificate" and "your workloads speak
SPIFFE and it just works": the first means writing Strato-specific rotation
handling into every service, the second means Envoy, go-spiffe, java-spiffe, and
spiffe-helper work unmodified.

## Certificates

Certificates are off for every guest until someone turns them on. Creating a VM
with [the identity daemon](#the-vm-daemon) turns them on for that VM. Then:

1. **The organization gets a certificate authority**, if it has none. Its key is
   created in the [key service](../deployment/key-service.md) and never leaves it
   ([ADR 0018](../adr/0018-key-service-for-guest-certificates.md)).
2. **The guest gets a name** in the organization's trust domain,
   `spiffe://org-<16 hex digits>.<platform domain>/vm/<id>` or `/sandbox/<id>`.
   Turning certificates off and on again keeps it.
3. **The host is told** in the next desired state, in the guest's
   `guest_certificate`: the name, and the guest's *placement generation*.
4. **The host asks for a certificate**: `POST /agent/vms/{id}/x509-svid` or
   `/agent/sandboxes/{id}/x509-svid` on the agent mTLS listener, with the
   placement generation and a signing request for a key that it has just made.
5. **It renews** at about half of the lifetime, each time with a new key.

### Who may be issued one

The control plane checks its own database on every request. The host supplies only
the guest's ID, the generation and a public key.

| Check | Answer if it fails | The host then |
| --- | --- | --- |
| The guest exists, is placed on this host, and is registered | `404`, always the same text | Withdraws |
| The generation is the guest's current one | `409` | Withdraws |
| The guest is meant to be running (a VM may be paused) | `409` | Withdraws |
| Certificates are on, and the name is in the domain of the organization that owns the guest's project now | `403` | Withdraws |
| The key service signs | `503` | Keeps the last certificate and tries again |

**The placement generation** (`vms.placement_generation` and its sandbox twin)
goes up each time a guest's host changes. A database trigger keeps it, so no code
path that moves a guest can forget. A host that lost a guest and got it back can't
use what it knew from the first time.

A project that moves to another organization stops getting certificates until
someone turns them on again, which gives each guest a name in the new domain.
Every request is logged and counts in
`strato_guest_certificates_total{guest,outcome}`. The
[audit trail](/deployment/audit-logging#guest-identity) gets an event only when the
answer changes, so renewals don't bury the refusals. The control plane remembers
the last answer in Valkey, and audits when it can't tell.

### Who knows what is wrong

The control plane sees requests and the key service. Whether a guest has a valid
certificate, and whether anything in it can fetch one, only the host knows. So each
agent sends counts in its heartbeat (`guest_identity_health`), and the control
plane turns them into metrics. The counts come from the agent's memory: a heartbeat
never waits for a guest or for the key service. They name no guest; the agent's log
does.
It also keeps each host's latest counts (`agents.guest_certificate_health`) for the
Issuers tab of the Workload Identity page.
[Guest certificates are failing](/deployment/observability#guest-certificates-are-failing)
shows how to tell the causes apart.

### What a certificate looks like

One URI name and nothing else: no subject, digital signature only, not an
authority. It lives an hour for a VM and 15 minutes for a sandbox, and the root is
sent beside it as the trust bundle. The bundle has a sequence number that goes up
when the root changes.

A certificate can't be revoked. Turning certificates off, stopping the guest or
moving it stops renewal and withdraws it from the guest, but a copy taken before
that works until it expires.

## The invariant this inherits

From [iam](./iam.md): **identity names the principal; it never carries
authorization.** A guest SVID grants nothing in Strato. It is a lookup key and
nothing else — what a workload may do comes from `role_bindings` against a
registered principal, which is what
[#789](https://github.com/samcat116/strato/issues/789) (per-VM
`WorkloadRegistration`, shipped as STR-55) and
[#492](https://github.com/samcat116/strato/issues/492) are for. Those are
independent of this document: this one produces identities; those make them
principals.

That independence is why per-VM registration could ship ahead of everything else
here, and unconditionally: a VM is a principal from the moment it is created, and
it holds nothing until an operator binds a role to it. See
[iam](./iam.md#guest-identities-issue-496) for why the opt-in switch #789
originally specified was not built.

The corollary is a non-goal. No role, scope, project, or claim is ever encoded
into a guest's SPIFFE ID or into the SVID's extensions. The path carries a UUID
and nothing else.

## What the guest actually gets

A Unix domain socket inside the guest, at a conventional path
(`/run/spire/sockets/agent.sock`), speaking the standard SPIFFE Workload API:

- `FetchX509SVID` — the guest's own SVID and key, re-delivered on every rotation
  for as long as the stream is held.
- `FetchX509Bundles` — the trust domain's X.509 authorities, plus the roots of
  any domain the guest's entry federates with.

Set `SPIFFE_ENDPOINT_SOCKET` and every SPIFFE-aware library finds it. Nothing in
the guest needs to know Strato exists.

The shipped JWT path is deliberately separate from that future socket. A guest
first completes the IMDSv2 PUT handshake, then GETs
`/strato/v1/identity?audience=<audience>` with its session token. The path is not
under `/latest/`, because it is a Strato credential surface rather than an
EC2-compatible metadata document. Issuance is disabled when the VM's published
audience policy is empty; an unlisted audience is refused before any SPIRE call.
Tokens use a five-minute request TTL, never exceed fifteen minutes on this
surface, and refresh at half-life. If that refresh fails, the agent serves the
cached token only until its signed expiry.

## The attestation model

The problem SPIRE cannot solve on its own: **workload attestation inspects a
local process**. The `unix` attestor reads `/proc`; the `docker` and `k8s`
attestors ask a container runtime. A guest inside a microVM is none of these —
from the host's point of view there is a `qemu-system` or `firecracker` process,
and everything interesting is on the other side of a hardware boundary. There is
no attestor plugin that can see into it, and writing one would mean
reconstructing facts the hypervisor already knows.

Which is the whole argument: **Strato does not need a SPIRE attestor plugin for
guests, because Strato created the guests.**

So the chain runs like this:

1. **The control plane creates the registration entry.** It knows the guest
   exists and knows which node hosts it, because it placed it there:

   ```
   spiffeID  = spiffe://<td>/vm/<vm-uuid>
   parentID  = spiffe://<td>/node/<node-name>
   selectors = [ strato:instance:<vm-uuid>, strato:kind:vm ]
   ```

   This is the same `BatchCreateEntry` call
   `SPIRERegistrationService.prepareAgent` already makes for node identities
   (`control-plane/Sources/App/Services/SPIFFE/SPIRERegistrationService.swift`).

   **Both IDs are in one trust domain, and that is a constraint rather than a
   simplification.** SPIRE validates a registration entry's SPIFFE ID *and* its
   parent ID as members of the serving server's own trust domain, so an entry
   cannot span two. See [the placement prerequisite](#the-placement-prerequisite)
   for what that costs, because it is not free.

2. **SPIRE syncs that entry only to the node it is parented to.** This property
   is load-bearing and easy to undersell: the node scoping Strato would
   otherwise have to implement — and remember to keep implementing — as an
   explicit "is this VM actually placed here?" check falls out of SPIRE's entry
   distribution for free. A node that does not host a guest never receives that
   guest's entry, so it cannot obtain that guest's SVID even if strato-agent on
   it is fully compromised.

3. **strato-agent subscribes as an authorized delegate.** SPIRE's
   [Delegated Identity API](https://spiffe.io/docs/latest/deploying/spire_agent/#delegated-identity-api),
   served on the agent's admin socket, exists for exactly this case: a process
   that supplies "the selectors that would normally be obtained during workload
   attestation" on another workload's behalf. The local SPIRE agent attests
   strato-agent through its ordinary `unix` attestor and checks the resulting
   SPIFFE ID against `authorized_delegates` — re-checked on **every** stream
   update, so revoking a delegate takes effect without restarting anything.

4. **strato-agent decides which guest receives it.** It can do this soundly
   because the host↔guest channel is per-guest and kernel-mediated: a
   Firecracker vsock socket path belongs to exactly one sandbox; a vhost-vsock
   peer CID belongs to exactly one VM. There is no credential to check and none
   to steal. **The transport is the attestation.**

### The placement prerequisite

Because an entry cannot span trust domains, the guest's identity and its hosting
node's identity must live in the same one — and a node attests to exactly one
SPIRE server. If each organization had its own, a node attested to organization
A's server would have a node ID in A's domain and a cache holding only A's
entries. **So a guest could only get an identity on a node that belongs to its
own organization.**

That is not true today. `Agent.hostsForeignWorkloads`
(`control-plane/Sources/App/Models/Agent.swift`) exists precisely because it
isn't:

> Until the scheduler and volume placement enforce org-scoped placement (phase 2
> of the hierarchy overhaul), an agent may host workloads from another tenant.

For such a guest there is no server that can create an entry parented to its
hosting node, and both properties this design leans hardest on — node scoping
falling out of entry sync, and the delegate reading *this node's* cache — stop
applying. This is a hard dependency. Today every node and guest is in the
platform domain, which is a **degraded** mode rather than an equivalent one: the
entry composes, but every tenant's guests are issued by one CA.

Two ways forward, and the choice materially changes staging items 1 and 5:

- **Wait for org-scoped placement** (hierarchy overhaul phase 2), and treat
  per-org guest identity as blocked on it. Simplest, and the node keeps one
  spire-agent and one delegate grant.
- **One spire-agent per organization per node**, each attested to that org's
  server, each with its own admin socket and its own `authorized_delegates`
  entry. This works under mixed-tenancy placement, at the cost of N agents and N
  delegate grants per node — and it widens the "nothing else may be parented to
  a node's SPIFFE ID" invariant into N separate invariants to hold.

Until one is picked, the org-trust-domain part of this design is a statement of
intent. The attestation mechanism below is independent of it and works on the
platform domain today, which is what the spike ran on.

### Proven, not assumed

Step 3 was the one genuinely uncertain link, so it was spiked before anything
else was designed around it. `strato-agent spiffe-delegated-probe` (added by
STR-16) dials the admin socket, subscribes with a guest's selectors, and reports
one of four outcomes. See [the appendix](#appendix-verifying-this-on-a-node) for
the recipe and [What the spike proved](#what-the-spike-proved) for the results.

One finding is worth pulling forward, because a prior issue
([#784](https://github.com/samcat116/strato/issues/784)) recorded the opposite:
**SPIRE does not restrict delegated selectors to known attestor plugin names.**
`SubscribeToX509SVIDs` parses them with `api.SelectorsFromProto` and hands them
straight to `manager.SubscribeToCacheChanges`, with no plugin lookup anywhere in
the path. A synthetic `strato:instance:<uuid>` selector works exactly as well as
`unix:uid:0`, which makes sense once you notice that the delegate — not a
plugin — is what vouched for the workload.

## Naming

| Path | Names | Status |
|---|---|---|
| `spiffe://<td>/node/<name>` | a hypervisor node (join-token attestation) | existing |
| `spiffe://<td>/agent/<name>` | the strato-agent workload on that node | existing, reserved |
| `spiffe://<td>/control-plane` | the control plane | existing |
| `spiffe://<org-td>/vm/<vm-uuid>` | **a guest VM** | minted by STR-55; reserved |
| `spiffe://<org-td>/sandbox/<sandbox-uuid>` | **a guest sandbox** | minted by STR-166; reserved |

`<org-td>` is the same domain as the hosting node's `<td>` — see
[the placement prerequisite](#the-placement-prerequisite).

`/vm/` is fixed by [#789](https://github.com/samcat116/strato/issues/789) and
adopted verbatim rather than re-litigated. `/sandbox/` is its twin.

**The UUID is lowercased** (`GuestIdentity.path(forVM:)`). The spelling is
load-bearing rather than cosmetic: the URI is matched by exact string on the way
back in — `WorkloadRegistry.resolve` filters `spiffe_id` for equality, and the
JWT-SVID authenticator hands it a token's `sub` verbatim — so two spellings of
one identity is a lookup key that misses. Lowercase also matches every other
UUID-derived identifier in the codebase (Cedar entity ids, OVN names) and the
already-lowercased trust domain, so the URI is not half-and-half.

Two prefixes rather than a shared `/instance/`: the kind is already a
first-class discriminator everywhere else — `resource_kind` on operations
(`virtual_machine | sandbox`, see `CONTEXT.md`) and `WorkloadKind` on the wire
(`vm | sandbox`) — and collapsing it in the identity namespace would be the one
place it does not hold.

**UUIDs, never names.** A VM's name is mutable and reusable; a SPIFFE ID that can
be re-pointed at a different resource is a lookup key that lies, and every
consumer of it — role bindings, audit logs, a peer's authorization policy —
would silently follow the rename.

**The organization's trust domain, not the platform's.** Guest identities belong
in a domain of the organization's own,
so a customer's workloads mTLS with each other without ever chaining to the
platform CA that also signs Strato's own infrastructure. A guest's
[certificate](#certificates) is in that domain. Its registration, which STR-55 and
STR-166 write, keeps a name in the platform domain, and that is the one Strato
authorizes and puts in JWT-SVIDs.

**The choice is frozen at create.** The URI is composed once, when the
registration row is written, and never moves — a SPIFFE ID that can be re-pointed
is the same lie a mutable name would be. The certificate name is composed when
certificates are turned on, and changes only if the guest's project has moved to
another organization by the next time.

Both prefixes are reserved in `WorkloadRegistry.validateRegistrable` exactly as
`/agent/` is, so a system administrator cannot hand-register a URI that a guest
will later be minted into. The minting path deliberately does *not* route
through `validateRegistrable` — its contract is validating a URI supplied to a
registration API — so reserving the prefix does not break guest creation.

## Selectors, and the subset hazard

Every guest entry carries two selectors:

```
strato:instance:<uuid>     # the uniqueness carrier — mandatory
strato:kind:vm|sandbox     # makes a cross-kind match structurally impossible
```

The `kind` values are `WorkloadKind`'s raw values
(`shared/Sources/StratoShared/WorkloadKind.swift`), not a third spelling of the
same distinction.

SPIRE matches an entry when the **entry's** selector set is a subset of the
**requested** set. Requesting more selectors therefore matches *more* entries,
not fewer, which is the opposite of the intuition most people bring to a filter.
Two rules follow, and both are security properties rather than style:

1. The agent subscribes with a guest's **exact** selector set. Never a superset,
   never a catch-all.
2. **No entry may carry only non-unique selectors.** An entry with just
   `strato:kind:vm` would be matched by every per-instance subscription on the
   node. `strato:instance:<uuid>` is mandatory on every guest entry, and
   `strato:kind` never appears alone.

Selector values may themselves contain colons, so parsing splits on the **first**
colon only — matching SPIRE's own `api.SelectorsFromProto`. `DelegatedSelector`
in `agent/Sources/StratoAgentSPIFFE/DelegatedIdentityClient.swift` does this.

## Delivery: vsock, terminating in a Workload API socket

strato-agent becomes a **per-node guest Workload API gateway**. For each guest it
hosts it holds one delegated-identity subscription and serves a minimal Workload
API over that guest's vsock channel, **one identity per connection** — a guest
cannot enumerate, request, or even name any identity but its own. Inside the
guest, a small forwarder pipes vsock ↔ `/run/spire/sockets/agent.sock`.

Why this shape:

- **vsock is the only channel that generalizes.** A sandbox's guest network is
  optional and host-gated (STR-103) — it has none unless its project asked for
  one and its host can realize one — so no IP-based option works for every
  sandbox. Firecracker has no virtio-serial,
  which eliminates the channel QEMU VMs already have. vsock is the one transport
  both hypervisors can carry.
- **Attestation is free** — see step 4 above.
- **It is a stream, so rotation is a push.** No polling, no re-provisioning, no
  restart, and no "certificate expired at 3am" class of incident.
- **The guest runs unmodified software**, which is the product claim.

### The host's Workload API server

`GuestWorkloadAPI` (`agent/Sources/StratoAgentSPIFFE/`) is one server per guest.
It is created for a single `GuestWorkload` and refuses a credential whose SPIFFE
ID belongs to any other, so no request can reach another guest's identity. It
answers `FetchX509SVID` and `FetchX509Bundles`, both as streams that push each
change, and nothing else:

| Situation | Answer |
|---|---|
| No `workload.spiffe.io: true` header | `INVALID_ARGUMENT` |
| Certificate not issued yet, or expired without a renewal | `UNAVAILABLE`, which clients retry |
| Identity switched off, or the guest is not on this host | The connection is closed; a call caught in between gets `PERMISSION_DENIED` |
| JWT-SVID calls | `UNIMPLEMENTED`; VMs get those tokens from the metadata service |

Certificates come from a `GuestCredentialSource`, which reports `issuing`,
`issued` or `withheld` for a guest. The agent uses
`GuestCertificateManager`, which obtains and renews them.

`GuestIdentityListener` accepts the connections and decides whose they are from
the transport alone:

- **VMs** share one AF_VSOCK listener on port 1025. The kernel reports the
  caller's context ID, and `VsockCIDAllocator` says which VM holds it.
- **Sandboxes** each have a Unix socket of their own, because Firecracker
  connects a guest's dial of port 1025 to `<vsock socket>_1025`. The agent
  creates it with mode 0600, owned by the sandbox's jail user.

A guest can hold 32 connections, and 32 more that are being refused or have not
sent their opening line.

### Per-hypervisor status

- **Sandboxes: ready** from control protocol 6
  ([below](#the-sandbox-channel)). Guest PID 1 is ours (`sandbox-guest/init/`,
  Rust), and the forwarder is part of it.
- **VM transport: ready behind an opt-in.** A VM created with
  `guestAgentEnabled` or `guestIdentityEnabled` receives a fixed-CID
  `<vsock model='virtio'>` device from `DomainXMLBuilder`; VMs that do not opt in keep their existing PCI topology.
  `VsockCIDAllocator` assigns from the host-global namespace and the VM manifest
  persists each assignment, so collisions across re-adoption and restart are
  handled — see [agent](./agent.md#vsock-context-ids-str-72). Linux preflight
  checks `/dev/vhost-vsock` at startup; platforms without `vhost_vsock` report
  the transport as unsupported rather than failed.
- **The guest daemon for VMs** is `strato-guest-identity`
  ([below](#the-vm-daemon)), installed once by cloud-init. Cloud-init is
  a legitimate **bootstrap** channel: it installs the daemon and **never carries
  an SVID**. That distinction is the difference between a one-shot channel used
  correctly and one used as a credential store, and it should survive any later
  round of simplification.

### The channel

The guest always dials: CID 2, port 1025 (`sandbox-guest/init/src/identity_channel.rs`).
Each Workload API client in the guest gets a vsock connection of its own. The
first line in each direction is JSON of at most 1 KiB:

```json
{"type":"open","protocol_version":1,"role":"stream","forwarder_version":"0.4.1"}
{"type":"ready"}
{"type":"refused","reason":"disabled","message":"identity is off for this VM"}
```

After `ready`, a `stream` connection carries raw Workload API bytes (HTTP/2) that
the forwarder does not parse. The opening line makes no identity claim. The host
knows which guest dialed from the transport.

- Refusal reasons are `disabled`, `unsupported_version`, `not_placed`, and `busy`.
  A forwarder keeps retrying after any of them, at most 60 seconds apart, so
  identity can be switched on for a running VM.
- **The host stops serving by closing connections.** The guest caches nothing, so
  a disabled, deleted or moved workload has nothing left to serve. A certificate
  that a client already fetched stays valid until it expires.
- "No certificate yet" is not a refusal. The connection is `ready` and the gRPC
  call fails with `UNAVAILABLE`, which standard clients retry.
- `presence` is one silent connection that a VM daemon holds open. It lets the
  host tell a missing or incompatible daemon apart from an issuance or renewal
  failure, even when nothing in the VM is asking for an identity. It stays open
  while identity is switched off, so an installed daemon never reads as missing.
  Only a `stream` is refused as `disabled`.

### The sandbox channel

In a sandbox the agent decides when the socket exists. It sends
`set_identity_channel` over the control connection, and the guest's init creates
or removes `/run/spire/sockets/agent.sock` before it answers. The agent asks for
it when both are true: the sandbox's identity is on, and the guest has answered
under the sandbox's own ID and nonce. `SandboxIdentityChannel` keeps the two
sides in step and retries every 5 seconds.

- **The channel is closed before every pause**: a stop, a checkpoint, a
  suspension or a restore. Firecracker cannot snapshot a vsock device that has
  live connections. The agent opens it again once the guest is running. Clients
  see a broken stream and reconnect.
- **An agent restart** ends the connections but leaves the guest's socket. The
  new agent sets it again, whatever state it was in.
- **Guests that cannot have it** are left alone. A guest from before version 6
  keeps running without an identity until the sandbox is recreated from a newer
  guest image, and the agent logs that once. So does a guest built with the
  idle policy (version 5), whose activity accounting does not cover identity
  connections.
- **The workload may start first.** The socket appears shortly after the guest
  is up, so a client has to retry its first connection, as the standard ones do.

### The VM daemon

`strato-guest-identity` is one static binary with two systemd units. systemd owns
the socket and passes it in, so a daemon restart changes neither its inode nor a
bind mount of it into a container. The socket is open to every local process: the
identity is the VM's, and **the VM is the security boundary**, not a user or a
container in it. If something else already owns the socket path at first boot, such
as a SPIRE agent in the tenant's image, the installer leaves the units disabled and
says so in cloud-init's output. A tenant who adds such an agent later should disable
them: they start before it at every boot.

A release publishes `strato-guest-identity-<arch>.tar.gz` and
`guest-identity-manifest.json`. `GuestIdentityBootstrap` renders the installer,
which verifies the SHA-256 for a pinned release and never updates the daemon
afterwards.

`guestIdentityEnabled` on a VM installs the daemon at first boot. It is off by
default, fixed when the VM is created (it adds a vsock device), and needs a QEMU
host whose agent offers `workload/vm-guest-identity-v1`. It says only that the VM
has the daemon. Whether the VM may be issued [certificates](#certificates) is a
separate setting on its workload registration. Creating the VM turns that on too,
so the create answers `503` while the key service is missing or unreachable.
`PUT /api/vms/{id}/certificate-issuance` changes it later without touching the VM.

The hosting agent reports the presence connection as
`guestIdentityObservation { daemon, daemonVersion, checkedAt }`. Daemon trouble
therefore never looks like an issuance failure:

| `daemon` | Meaning |
|---|---|
| `connected` | The daemon is running, and `daemonVersion` says which one |
| `absent` | No daemon is connected: still booting, not installed, or stopped. Also for up to a minute after the agent restarts |
| `incompatible` | A daemon connected with a channel version the host doesn't speak |

Clients show an observation older than 90 seconds, or none, as Unknown.

## Rotation, revocation, migration, and forks

- **Rotation**: SPIRE pushes each new SVID down the delegated stream; the agent
  forwards it; the guest's own Workload API stream delivers it. Lifetime is the
  entry's `x509SVIDTTLSeconds` (`SPIRERegistrationConfig.svidTTLSeconds`,
  default one hour).
  **Not every push is a rotation.** When the delegated stream ends normally — a
  spire-agent restart or config reload — the client re-dials and SPIRE re-sends
  the current set unchanged. The subscription manager must dedupe by (SPIFFE ID,
  certificate serial) before forwarding, or every local SPIRE restart becomes a
  spurious rotation pushed to every guest on the node.
- **Revocation is entry deletion.** Deleting the entry makes SPIRE push an
  **empty** SVID set — the identity is torn down within seconds rather than
  outliving the decision by up to a full TTL. This is a capability a
  centrally-minted SVID cannot offer at all, and the spike verifies it directly.
- **Migration means re-parenting the entry** to the destination node before the
  guest resumes there; the source node's stream then empties on its own. This is
  the one piece with real distributed-systems risk — ordering against the resume
  — and it gets its own issue rather than a footnote.
- **Forks and clones** (STR-173): a checkpoint-forked sandbox is a *new*
  principal and must not inherit its parent's key. Because identity is pushed
  over a live channel rather than baked into a config drive or an image, this
  composes with the existing `reidentify` machinery
  ([#427](https://github.com/samcat116/strato/issues/427), and the clone-safety
  policy in [sandboxes](./sandboxes.md)) instead of fighting it. Every rejected
  alternative below fails this case, most of them silently. Three rules:
  1. **A fork is a create.** It runs the sandbox create transaction under its own
     freshly drawn id, so it gets its own `workload_registrations` row and
     SPIFFE ID and holds none of the bindings its source's principal holds.
     Nothing copies or re-points the source's row.
  2. **Nothing the host archives carries identity.** A checkpoint is
     `memory.snap`, `vmstate.snap`, `rootfs.ext4` and `config.img`, and the
     config drive, `launch` and `reidentify` carry a sandbox's *name* and a
     host↔guest liveness nonce, never a credential.
     `SandboxForkIdentitySafetyTests` pins each schema against a reviewed key
     list, so moving identity into any of them fails a test rather than a fork.
  3. **Guest memory is the exception, and it gets a fence.** "Nothing in the
     snapshot to clone" holds for the disk and the config drive, not for RAM.
     Once SVIDs are delivered, a checkpoint taken while one was live holds its
     private key in `memory.snap`, in the forwarder and in every workload that
     fetched it, and nothing can scrub a workload's heap. X.509 SVIDs cannot be
     revoked one by one (deleting the entry stops *new* issuance), so the only
     bound is expiry. The fence is built (STR-382), ahead of anything that
     delivers a credential:
     - The hosting agent keeps, per sandbox, the latest `notAfter` it has ever
       delivered (`SandboxCredentialLedger`, durable under
       `<sandbox storage>/credential-records/`). It never moves back, so neither
       an agent restart nor a restore of older memory shortens it.
     - Capture reads it while the guest is paused and reports it with the
       snapshot's facts (`guest_credential_not_after`). The Unix epoch means "was
       handed none"; absence means "no record".
     - Fork admission, under the lineage lock and on the database clock, answers
       `409` with `Retry-After` until that instant has passed. With no record it
       refuses outright if the guest's control-protocol version could have
       carried a credential. Only v4 and v5 are known not to, so the version
       that adds the channel is fenced without further changes.

     Restore *in place* is unaffected: it is the same principal. Short SVID TTLs
     for sandboxes shorten the wait.

     Delivery keeps its side of this (STR-170). The Workload API server calls
     `recordDelivery` before each SVID it writes, and sends nothing if that
     fails. `reidentify` first closes any socket the checkpoint carried, and the
     agent opens the fork's channel only once it has succeeded, with a server
     created for the **fork's** ID. If a sandbox can ever move to another host,
     its ledger has to move with it.

## Trust and blast radius

State this without softening, because it is the real cost of the design:

> A SPIRE delegate is **unconstrained**. It may subscribe with any selectors and
> receives any SVID in that node's cache. SPIRE 1.16.1 has no per-delegate
> selector scoping — `pkg/agent/api/delegatedidentity/v1/service.go` checks only
> that the caller's SPIFFE ID appears in `authorized_delegates`.

Why that is nonetheless acceptable here:

- **The cache is node-scoped.** It holds only entries parented to that node: the
  agent's own, plus the guests it hosts. So the delegate grant's reach is exactly
  *"the guests running on this node"* — which is already strato-agent's reach. It
  spawns those processes, owns their disks, and can read their memory through the
  hypervisor. **The grant adds no capability the agent did not already have**, and
  a node compromise remains a node-scoped incident.
- **The invariant that must keep holding**, stated so it can be checked: *nothing
  other than the agent's own entry and guest entries may ever be parented to a
  node's SPIFFE ID.* If a future colocated component is parented there, it
  immediately becomes reachable by the delegate. This is exactly the kind of
  thing that gets violated by accident two years later, so it belongs in review
  checklists, not just in prose.
- **Key custody.** SPIRE mints the key and hands it to the delegate, so a guest's
  private key transits strato-agent's memory and the vsock channel. This is
  inherent to any host-mediated delivery. The only design that avoids it is
  in-guest CSR generation, and that is a genuine advantage of the rejected
  `MintX509SVID` route — which buys nothing against a threat model in which the
  host can read guest RAM anyway.
- **Socket hygiene**: `/var/run/spire/admin.sock`, root-owned, in a 0700
  directory on installed hypervisor hosts, never reachable from a guest
  container or Firecracker jail (`SandboxJailPlan` must not gain a path to it).
  Containerized control-plane deployments use a separate root-owned, setgid
  directory shared only between their SPIRE agent and the explicitly
  registered delegate; the Workload API volume and guest workloads never see
  it.
- **Off by default.** The admin socket and `authorized_delegates` ship behind an
  explicit installer opt-in. This stands on its own merits and no longer mirrors
  anything at the VM layer: #789 originally specified "opt-in per VM, default
  off", but per-VM registration shipped unconditional (STR-55), because a
  registration with no role bindings authorizes nothing and the switch would have
  been a second lock on a door the authorization model already holds shut.
  Granting the delegate is a different question with a different answer —
  it is a *node*-level trust change, and it means every guest on that node could
  be issued an SVID if the agent were compromised. That is an operator decision.

## Rejected alternatives

Each is killed by a specific fact about Strato, not by taste.

**1. A nested SPIRE agent inside the guest, `x509pop` node attestation.**
The most SPIFFE-idiomatic option, and the one that deserves the most careful
rebuttal. Killed three times over: (a) the guest must reach the SPIRE *server*
over the network, and sandboxes have no network; (b) the per-guest x509pop
keypair is itself a secret that must be delivered into the guest, so this does
not solve the delivery problem — it relocates it into a *one-shot, at-rest* form
that survives cloning; (c) it makes every guest an attested **node**, turning a
fleet-sized workload population into a fleet-sized node table with node-eviction
semantics and per-guest attestation state on the platform's SPIRE server.

**2. `tpm_devid` node attestation.** Superficially attractive because Strato does
run swtpm for VMs. Killed by Firecracker having no TPM (so it cannot generalize
to sandboxes) and by per-guest DevID certificates requiring a device-identity CA
— a larger project than this one.

**3. Firecracker MMDS.** This is now the Firecracker VM transport for the
ordinary EC2 metadata document (STR-67), with no host-side networking. It is
still rejected as a Workload API or private-key delivery mechanism: MMDS is a
pull-only, agent-refreshed snapshot readable by anything in the guest that can
reach the link-local address, with no rotation stream and no per-workload
isolation inside the VM. It also remains intentionally absent from sandboxes,
whose guest contract is `SandboxConfigDrive`, and has no QEMU-vsock counterpart
for this identity protocol.

**4. cloud-init `write_files`.** The NoCloud ISO is built once during `createVM`
and attached read-only — structurally a one-shot bootstrap channel. It cannot
rotate an hour-lived credential, and it is VM-only. **Kept for what it is good
at**: installing the guest daemon.

**4b. The instance metadata service** (`InstanceMetadata`, STR-48). This one
answers cloud-init's objection — it rides the desired-state sync, so it is
level-triggered and an edit propagates on the next sync rather than needing a
rebuilt disk. It is still the wrong place for an SVID, for reasons its own
doc comment states plainly: it is "a publication boundary, not an internal
DTO", where "every field is readable by any process inside the VM that can reach
the link-local address." A private key published to every process in the guest
cannot support per-workload identity *within* the guest, which is the point of
running a Workload API there. It also needs guest networking (so, no sandboxes)
and would route key material through the control plane and the sync — the
`MintX509SVID` problem by another road. **What it is good for**: publishing the
guest's own SPIFFE ID, which is not a secret and which in-guest tooling
otherwise has to learn from its certificate.

**5. The sandbox config drive.** `SandboxConfigDrive.standardBlockImageBytes`
(256 KiB) is part of the warm-snapshot cache key, so growing the document
silently disables warm start. Worse, the drive is written before boot and its
contents are baked into snapshot device state — it is a *template* shared across
warm-started sandboxes, which is precisely the wrong place for a per-instance
secret, and a fork would clone it.

**6. Control-plane-minted SVIDs (`MintX509SVID` / `MintJWTSVID`).** Retained for
its own use case — see the next section — but rejected as the general guest
mechanism, because a minted SVID lives **outside SPIRE's entry model**: no entry
means no revocation by deletion (TTL-bounded only), no selector scoping, and no
rotation stream, so every renewal becomes a control-plane round trip over the
agent WebSocket, for every guest in the fleet, forever. Node scoping also has to
be re-implemented as an explicit placement check rather than falling out of entry
sync.

STR-57 is that retained JWT use case. Its agent-facing HTTP route performs the
cost named above explicitly: `vm.hypervisorId` must equal the authenticated
agent row's id before the controller will contact SPIRE. A node therefore cannot
mint an identity for a VM currently placed elsewhere. The result remains a
TTL-bounded bearer token, not the rotating X.509/Workload API identity below.

**7. Passing the SPIRE agent's Workload API socket into the guest** (virtiofs,
9p, or any passthrough). Killed by semantics rather than plumbing: the SPIRE
agent attests the *calling process*, so whatever the guest reached would be
attested as the host-side proxy. The guest would receive **strato-agent's**
identity, not its own.

## Relationship to the existing issue cluster

[#784](https://github.com/samcat116/strato/issues/784) / #789 / #791 / #792 /
#796 form a coherent, already-designed cluster, and #784 explicitly rejects
delegated identity. That rejection is not being overturned — it answers a
different question.

|  | #784's cluster | This document |
|---|---|---|
| Problem | a VM authenticating **to the Strato API** | the guest's **own** service-to-service mTLS |
| Credential | JWT-SVID, bearer | X.509 SVID + key + trust bundle |
| Lifecycle | minted centrally, one-shot | rotating stream, revocable by entry deletion |
| Consumer | Strato's own API | unmodified SPIFFE-aware software in the guest |

`MintJWTSVID` cannot serve the second row: there is no bundle, no rotation, and
nothing for a go-spiffe client to attach to. Both routes coexist.

Two of #784's three stated objections still stand and are answered above — it
does require `authorized_delegates` on every node (hence the opt-in installer
flag) and a new proto plus per-guest entries (both now done or scoped). The
third — *"a VM is not a local process, so there are no selectors to attest
against"* — is the one the spike disproves: delegated selectors are not
validated against attestor plugins, so a synthetic selector type is fine.

#789 landed first, as STR-55, which is exactly what "either order" meant: this
document produces the identity, #789 makes it a principal, and a VM is a
principal today whose SVID does not exist yet. The one thing #789 shipped
differently from its filing is the opt-in switch, which was dropped — see
[iam](./iam.md#guest-identities-issue-496).

## What the spike proved

`strato-agent spiffe-delegated-probe` (in `agent/Sources/StratoAgentRuntime/`, with the
client and report types in `StratoAgentSPIFFE`) reports one of four outcomes:
`DELEGATED IDENTITY OK`, `REFUSED`, `UNAVAILABLE`, or `NO ENTRY MATCHED`. The
last is deliberately not a success: an empty SVID set is a normal, meaningful
answer from this API, and reporting it as OK would make the whole exercise
meaningless.

The runs below are against a real SPIRE 1.9.6 server and agent, join-token
attested, with a synthetic `strato:` selector type — not a fake. The same checks
pass on 1.16.1, where a revocation reached the agent within ten seconds.

**1. The mechanism works.** An entry parented to this node, with selectors no
attestor plugin produces, yields a guest SVID to the delegate:

```
SPIRE delegated identity probe
  admin socket   /tmp/spike/admin.sock (present)
  selectors      strato:instance:11111111-1111-1111-1111-111111111111  strato:kind:vm
  identities     1
    spiffe://strato.local/vm/11111111-1111-1111-1111-111111111111
      expires    2026-08-06T01:54:39Z (in 59m)
      chain      1 certificate(s)
      key        138-byte PKCS#8 private key received (not printed)
      federates  (none)
  trust bundles  strato.local: 1 X.509 authority

DELEGATED IDENTITY OK
```

That SPIFFE ID names a VM. No workload attestor on the host could have produced
it, because there is no such workload on the host.

**2. The delegate grant is what does the work.** With the agent's SPIFFE ID
swapped out of `authorized_delegates` and spire-agent restarted, the same call
fails closed:

```
  detail         SPIRE refused this process as a delegate (caller not configured as an
                 authorized delegate). Add this agent's SPIFFE ID to `authorized_delegates`
                 in the `agent { }` block of /etc/spire/agent.conf and restart spire-agent.

DELEGATED IDENTITY REFUSED — this agent's SPIFFE ID is not in authorized_delegates in the
agent { } block of /etc/spire/agent.conf
```

**3. Node scoping is real, not a convention.** An entry with the *exact* right
selectors but `-parentID spiffe://strato.local/node/other-node` is invisible
here — the server never synced it to this node, so the delegate cannot reach it
no matter what it asks for:

```
  selectors      strato:instance:22222222-2222-2222-2222-222222222222  strato:kind:vm
  identities     0

NO ENTRY MATCHED — no registration entry with these selectors has synced to this node;
check the entry's parentID is spiffe://<trust-domain>/node/<this-node>
```

This is the structural property the whole design leans on, and it holds without
Strato writing a placement check.

**4. Revocation propagates in seconds, not in a TTL.** With `--watch` held open
and `spire-server entry delete` run in another shell, the stream pushed an empty
set — the SVID had 59 minutes left:

```
    spiffe://strato.local/vm/11111111-1111-1111-1111-111111111111
      expires    2026-08-06T01:55:51Z (in 59m)
DELEGATED IDENTITY OK

  identities     0
NO ENTRY MATCHED — ...
```

This is the clearest separation from a centrally-minted SVID, which can only be
outlived.

### One thing the spike corrected

`delegatedidentity.proto` documents `ca_certificates` as "a map keyed by trust
domain name". SPIRE (seen on 1.9.6 and 1.16.1) actually writes `caCerts[td.IDString()]` — the trust
domain's SPIFFE ID, `spiffe://strato.local`. Written to the comment, the
conversion produced a bundle map whose keys nothing could look up; the real
agent is what surfaced it. `DelegatedIdentityConversion.makeTrustBundles` now
normalizes both forms, and the unit test is parameterized over the two.

That is a small bug, but it is the kind of thing only a real server finds, and
it is the argument for spiking before designing further layers on top.

## Appendix: verifying this on a node

The original spike left `deploy/` unchanged. STR-164 adds the trust change as an
explicit node opt-in: re-run the enrollment's bootstrap command with
`--enable-guest-identity`. Without that flag, upgrades continue to omit both the
admin socket and delegate grant. The installer writes the following inside the
existing `agent { }` block and restarts spire-agent:

**1. Enable the admin socket.** Add `--enable-guest-identity` to the installer
command. Its resulting `/etc/spire/agent.conf` contains:

```hcl
    admin_socket_path = "/var/run/spire/admin.sock"
    authorized_delegates = ["spiffe://strato.local/agent/<node-name>"]
```

Then `systemctl restart spire-agent`. Two things go wrong here first:

- The path must **not** be inside (or under) the directory holding the Workload
  API socket. `deploy/agent/install.sh` puts that at
  `/var/run/spire/sockets/workload.sock`, and spire-agent refuses to start with
  *"admin socket cannot be in the same directory or a subdirectory as that
  containing the Workload API socket."* `/var/run/spire/admin.sock` is correct;
  `/var/run/spire/sockets/admin.sock` is not.
- The delegate is the agent's **workload** SVID (`spiffe://<td>/agent/<name>`),
  not its node ID (`/node/<name>`). Confirm with
  `spire-agent api fetch x509 -socketPath /var/run/spire/sockets/workload.sock`,
  run as root so the `unix:uid:0` selector matches.

**2. Mint a guest entry** on the SPIRE server (compose:
`docker compose exec spire-server /opt/spire/bin/spire-server ...`):

```sh
spire-server entry create \
  -spiffeID spiffe://strato.local/vm/11111111-1111-1111-1111-111111111111 \
  -parentID spiffe://strato.local/node/<node-name> \
  -selector strato:instance:11111111-1111-1111-1111-111111111111 \
  -selector strato:kind:vm \
  -x509SVIDTTL 3600
```

Check it targets the right node with
`spire-server entry show -parentID spiffe://strato.local/node/<node-name>`.

**3. Probe**, as root on that node:

```sh
strato-agent spiffe-delegated-probe \
  --selector strato:instance:11111111-1111-1111-1111-111111111111 \
  --selector strato:kind:vm
```

**4. Run the negatives**, which are the actual evidence: remove the delegate
authorization and re-run (expect `REFUSED`); create an entry parented to a
different node and probe for it (expect `NO ENTRY MATCHED`); and with `--watch`
running, `spire-server entry delete -entryID <id>` (expect an empty update within
seconds). Outputs from all four are in
[What the spike proved](#what-the-spike-proved).

The whole recipe runs against a throwaway SPIRE server and agent on one host —
no VMs, no hypervisor, no control plane — which is how the results above were
produced.

## Staging

Filed under [#496](https://github.com/samcat116/strato/issues/496):

0. ~~Per-VM `WorkloadRegistration` lifecycle (#789).~~ **Done** — STR-55.
1. ~~Enable the SPIRE agent admin socket behind an opt-in installer flag
   (`deploy/agent/install.sh`, `deploy/compose/spiffe/`, Helm).~~ **Done — STR-164.**
2. ~~Reserve `/vm/` and `/sandbox/` in
   `WorkloadRegistry.validateRegistrable`.~~ **Done** — STR-165.
3. ~~Per-sandbox `WorkloadRegistration` lifecycle (STR-166).~~ **Done**: the
   sandbox twin of #789, unconditional for the same reason.
4. Guest SPIRE entry lifecycle parented to the hosting node, including
   re-parenting on placement change.
5. ~~Agent: per-guest certificates.~~ **Done** (STR-168), from the control plane
   and not through SPIRE's delegated identity API as first planned.
6. ~~Agent: minimal Workload API server, one identity per connection.~~
   **Done** — STR-169.
7. ~~Sandbox guest control protocol identity channel + in-guest forwarder.~~
   **Done** — STR-170, as control protocol 6.
8. ~~QEMU `vhost-vsock-pci` and host preflight.~~ **Done** — STR-76 (host-global
   CID allocation landed in STR-72).
9. ~~`strato-guest-identity` daemon for VMs, installed by cloud-init, and the VM
   setting that delivers it.~~ **Done** — STR-172.
10. Fork/clone identity safety (STR-173). **Done** for registration and archive
    state: forks are new principals and the archive is pinned credential-free.
    The guest-memory fence is done too, with the fork-side channel and the
    record of each delivery (STR-382).
11. Audit events and metrics for guest identity issuance and refusal. **Done for
    the STR-57 JWT path**; the future delegated X.509 path still needs its own
    lifecycle signals.
12. ~~Operator documentation.~~ **Done** — STR-174, in
    [Guest Identity](/deployment/guest-identity).

**Blocking item 0**, which has no issue yet because it is a choice rather than a
task: resolve [the placement prerequisite](#the-placement-prerequisite) — either
org-scoped placement (hierarchy overhaul phase 2) as a hard dependency, or one
spire-agent per organization per node. Items 1 and 5 are shaped differently
depending on which. Everything else, including the whole delivery path, is
independent of it.
