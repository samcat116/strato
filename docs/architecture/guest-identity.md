# Guest identity

Strato gives every VM and sandbox a SPIFFE identity of its own. This page covers
which identities a guest has, how JWT-SVIDs and X.509 certificates are issued and
delivered into the guest, where the trust boundaries are, and what happens when a
part fails. To turn certificates on and operate them, see the operator page,
[Guest Identity](../deployment/guest-identity.md).

::: warning
Live migration of a guest with certificates and ARM64 hosts are not yet validated
end to end. See [what has been tested](../deployment/guest-identity.md).
:::

## Two names per guest

| | Registration ID | Certificate name |
| --- | --- | --- |
| Form | `spiffe://<platform domain>/vm/<id>` or `/sandbox/<id>` | `spiffe://org-<16 hex digits>.<platform domain>/vm/<id>` or `/sandbox/<id>` |
| Trust domain | The platform's | The owning organization's |
| Exists | Always, from the guest's create transaction | Once certificates are turned on |
| API field | `spiffeId` | `certificateSpiffeId` |
| Used for | The guest as an [IAM](./iam.md) principal (`workload_registrations`), and the `sub` of its JWT-SVIDs | The guest's X.509 certificate, for its own service-to-service mTLS |

Rules that hold for both:

- **Identity names the principal; it never carries authorization.** Neither name
  grants anything in Strato. A guest holds only what `role_bindings` give its
  registration, and no role, scope, project or claim is encoded in a SPIFFE ID or
  a certificate extension.
- **The path is the kind and a lowercased UUID, never a name.** Names are mutable
  and reusable. `WorkloadRegistry.resolve` matches the URI by exact string, so
  one spelling is required (`GuestIdentity.path(forVM:)`, `path(forSandbox:)`).
- **The registration ID never changes.** The certificate name is composed when
  certificates are turned on, survives turning them off and on, and changes only
  if the guest's project has moved to another organization by the next time.
- **`/vm/` and `/sandbox/` are reserved** in `WorkloadRegistry.validateRegistrable`,
  so nobody can hand-register a URI that a guest is minted into.
- **A forked sandbox is a new principal** with its own registration. See
  [forks](#forks).

## JWT-SVIDs

A VM gets a JWT-SVID for its registration ID from the
[instance metadata service](../guide/instance-metadata.md). Sandboxes have no
JWT path.

1. The guest completes the IMDSv2 `PUT` handshake, then requests
   `GET /strato/v1/identity?audience=<audience>` with its session token. The
   path is not under `/latest/`: it is a Strato credential surface, not an
   EC2-compatible document.
2. The hosting agent checks the audience against the policy published in the
   VM's metadata and refuses an unlisted one before calling anything.
3. The agent calls `POST /agent/vms/{id}/jwt-svid` on the agent mTLS listener.
   The control plane verifies that the VM is placed on the calling agent, then
   has SPIRE mint the token.
4. The agent caches the token per `(VM, audience)` and refreshes it at half-life.
   If a refresh fails, it serves the cached token only until its signed expiry.
   The token's times are the control plane's. The agent moves them to the host's
   clock, by at most 60 seconds, and logs the difference when it refuses a token
   because the clocks are too far apart.

| Setting | Default | Meaning |
| --- | --- | --- |
| `GUEST_IDENTITY_AUDIENCES` | empty | Comma-separated audience allowlist. Empty disables issuance |
| `GUEST_IDENTITY_JWT_TTL` | 300 | Token lifetime in seconds when the agent requests none |
| `GUEST_IDENTITY_JWT_MAX_TTL` | 3600 | Upper bound in seconds |

The metadata endpoint requests five minutes and never serves a token that lives
longer than fifteen.

Tokens name an issuer, `<Strato>/api/public/identity`, where the control plane
serves an OpenID Connect discovery document and SPIRE's public keys
(`IdentityTokenIssuer`), so that
[other services](../deployment/guest-identity.md#let-other-services-take-a-vm-s-token)
can check them. It asks SPIRE for the keys at most once a minute, and goes on with
the last ones while SPIRE can't be reached. All organizations share the trust
domain and thus the issuer; a service tells their VMs apart by the subject. If
organizations ever get trust domains of their own, each needs an issuer of its own
below this path. SPIRE signs with RSA, because a Ceph Object Gateway takes nothing
else.

## Certificates

Certificates are off for every guest until someone turns them on. Creating a VM
with [the identity daemon](#the-vm-daemon) turns them on for that VM. Then:

1. **The organization gets a certificate authority**, if it has none. Its key is
   created in the [key service](../deployment/key-service.md) and never leaves it.
2. **The guest gets its certificate name** in the organization's trust domain.
3. **The host is told** in the next desired state, in the guest's
   `guest_certificate`: the name, and the guest's *placement generation*.
4. **The host asks for a certificate**: `POST /agent/vms/{id}/x509-svid` or
   `/agent/sandboxes/{id}/x509-svid` on the agent mTLS listener, with the
   placement generation and a signing request for a key that it has just made.
5. **It renews** at about half of the lifetime, each time with a new key.

The private key is made on the host and stays in `strato-agent`'s memory. It
reaches the guest only over that guest's own [channel](#the-channel).

### Who may be issued one

The control plane checks its own database on every request. The host supplies only
the guest's ID, the generation and a public key.

| Check | Answer if it fails | The host then |
| --- | --- | --- |
| The guest exists, is placed on this host, and is registered | `404`, always the same text | Withdraws |
| The generation is the guest's current one | `409` | Withdraws |
| The guest is meant to be running (a VM may be paused) | `409` | Withdraws |
| Certificates are on, and the name is in the domain of the organization that owns the guest's project | `403` | Withdraws |
| The key service signs | `503` | Keeps the last certificate and tries again |

**The placement generation** (`vms.placement_generation` and its sandbox twin)
goes up each time a guest's host changes. A database trigger keeps it, so no code
path that moves a guest can forget. A host that lost a guest and got it back can't
use what it knew from the first time.

A project that moves to another organization stops getting certificates until
someone turns them on again, which gives each guest a name in the new domain.
Every request is logged and counts in
`strato_guest_certificates_total{guest,outcome}`. The
[audit trail](../deployment/audit-logging.md#guest-identity) gets an event only
when the answer changes, so renewals don't bury the refusals. The control plane
remembers the last answer in Valkey, and audits when it can't tell.

### What a certificate looks like

One URI name and nothing else: no subject, digital signature only, not an
authority. It lives an hour for a VM and 15 minutes for a sandbox by default, and
the organization's root is sent beside it as the trust bundle. The bundle has a
sequence number that goes up when the root changes.

A certificate can't be revoked. Turning certificates off, stopping the guest or
moving it stops renewal and withdraws it from the guest, but a copy taken before
that works until it expires.

### Health reporting

The control plane sees requests and the key service. Whether a guest has a valid
certificate, and whether anything in it can fetch one, only the host knows. So each
agent sends counts in its heartbeat (`guest_identity_health`), and the control
plane turns them into metrics. The counts come from the agent's memory: a heartbeat
never waits for a guest or for the key service. They name no guest; the agent's log
does. The control plane also keeps each host's latest counts
(`agents.guest_certificate_health`) for the SPIRE and Hosts tab of the
Workload Registrations page.
[Guest certificates are failing](../deployment/observability.md#guest-certificates-are-failing)
shows how to tell the causes apart.

## Delivery into the guest

The guest sees a Unix socket at `/run/spire/sockets/agent.sock` that speaks the
standard SPIFFE Workload API, so go-spiffe, java-spiffe, Envoy and spiffe-helper
work unmodified once `SPIFFE_ENDPOINT_SOCKET` points at it.

- `FetchX509SVID` returns the guest's certificate and key, and pushes each
  renewal for as long as the stream is held.
- `FetchX509Bundles` returns the organization's root.

A forwarder in the guest pipes each client connection over vsock to
`strato-agent` on the host, which serves the API. vsock is the one transport that
both QEMU and Firecracker carry and that needs no guest network. Cloud-init only
installs the VM daemon; no boot-time channel (cloud-init, the sandbox config
drive, instance metadata) ever carries a certificate or key.

### The host's Workload API server

`GuestWorkloadAPI` (`agent/Sources/StratoAgentSPIFFE/`) is one server per guest.
It is created for a single `GuestWorkload` and refuses a credential whose SPIFFE
ID belongs to any other, so no request can reach another guest's identity. It
answers `FetchX509SVID` and `FetchX509Bundles`, both as streams that push each
change, and nothing else:

| Situation | Answer |
| --- | --- |
| No `workload.spiffe.io: true` header | `INVALID_ARGUMENT` |
| Certificate not issued yet, or expired without a renewal | `UNAVAILABLE`, which clients retry |
| Identity switched off, or the guest is not on this host | The connection is closed; a call caught in between gets `PERMISSION_DENIED` |
| JWT-SVID calls | `UNIMPLEMENTED`; VMs get those tokens from the metadata service |

Certificates come from a `GuestCredentialSource`, which reports `issuing`,
`issued` or `withheld` for a guest. The agent uses `GuestCertificateManager`,
which obtains and renews them.

`GuestIdentityListener` accepts the connections and decides whose they are from
the transport alone:

- **VMs** share one AF_VSOCK listener on port 1025. The kernel reports the
  caller's context ID, and `VsockCIDAllocator` says which VM holds it.
- **Sandboxes** each have a Unix socket of their own, because Firecracker
  connects a guest's dial of port 1025 to `<vsock socket>_1025`. The agent
  creates it with mode 0600, owned by the sandbox's jail user.

A guest can hold 32 connections, and 32 more that are being refused or have not
sent their opening line.

### The channel

The guest always dials: CID 2, port 1025 (`sandbox-guest/init/src/identity_channel.rs`).
Each Workload API client in the guest gets a vsock connection of its own. The
first line in each direction is JSON of at most 1 KiB:

```json
{"type":"open","protocol_version":1,"role":"stream","forwarder_version":"0.4.1"}
{"type":"ready"}
{"type":"refused","reason":"disabled","message":"workload identity is off for this guest"}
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

Sandbox guest PID 1 (`sandbox-guest/init/`) contains the forwarder. The agent
decides when the socket exists. It sends `set_identity_channel` over the control
connection, and the guest's init creates or removes
`/run/spire/sockets/agent.sock` before it answers. The agent asks for it when
both are true: the sandbox's identity is on, and the guest has answered under the
sandbox's own ID and nonce. `SandboxIdentityChannel` keeps the two sides in step
and retries every 5 seconds.

- **The channel is closed before every pause**: a stop, a checkpoint, a
  suspension or a restore. Firecracker cannot snapshot a vsock device that has
  live connections. The agent opens it again once the guest is running. Clients
  see a broken stream and reconnect.
- **An agent restart** ends the connections but leaves the guest's socket. The
  new agent sets it again, whatever state it was in.
- **Guests that cannot have it** are left alone. A guest whose control protocol
  is older than version 6 keeps running without an identity until the sandbox is
  recreated from a newer guest image, and the agent logs that once. So does a
  guest built with the idle policy (version 5), whose activity accounting does
  not cover identity connections.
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
afterwards. It takes the package from the VM's seed disk, where the host puts it,
and downloads it only if it isn't there
([details](./agent.md#strato-guest-agent-opt-in)).

`guestIdentityEnabled` on a VM installs the daemon at first boot. It is off by
default, fixed when the VM is created (it adds a fixed-CID virtio-vsock device),
and needs a QEMU host whose agent offers `workload/vm-guest-identity-v1`. Linux
agents check `/dev/vhost-vsock` at startup. The setting says only that the VM has
the daemon. Whether the VM may be issued [certificates](#certificates) is a
separate setting on its workload registration. Creating the VM turns that on too,
so the create answers `503` while the key service is missing or unreachable.
`PUT /api/vms/{id}/certificate-issuance` changes it later without touching the VM.

The hosting agent reports the presence connection as
`guestIdentityObservation { daemon, daemonVersion, checkedAt }`. Daemon trouble
therefore never looks like an issuance failure:

| `daemon` | Meaning |
| --- | --- |
| `connected` | The daemon is running, and `daemonVersion` says which one |
| `absent` | No daemon is connected: still booting, not installed, or stopped. Also for up to a minute after the agent restarts |
| `incompatible` | A daemon connected with a channel version the host doesn't speak |

Clients show an observation older than 90 seconds, or none, as Unknown.

## Trust boundaries

- **The control plane decides, the host only asks.** Names, organizations,
  signers and lifetimes come from the database. Of an agent's request, only the
  guest ID, the placement generation and the public key are used.
- **A host can get certificates only for guests placed on it**, under their
  current placement generation. A compromised host is a host-scoped incident: it
  holds the keys of its own guests, whose memory and disks it could already read.
- **Signing keys stay in the key service**, one per organization. The control
  plane can ask for signatures but cannot read or delete a key.
- **An organization's guests chain to that organization's root only**, never to
  the platform CA that signs Strato's own infrastructure.
- **The transport is the attestation.** A vhost-vsock context ID belongs to one
  VM, and a Firecracker vsock socket to one sandbox. The opening line carries no
  credential to check or steal, and a guest cannot name any identity but its own.
- **Inside a guest there is no boundary.** Every process that can open the
  socket gets the guest's certificate and key.

`strato-agent spiffe-delegated-probe` and the installer's
`--enable-guest-identity` flag exercise SPIRE's delegated identity API. Guest
identity does not use it, and the flag should stay off.

## Renewal and failure

| Event | Behavior |
| --- | --- |
| Renewal | At about half the lifetime, with a new key. The new certificate is pushed down every open `FetchX509SVID` stream |
| Key service or control plane unreachable | The host keeps serving the last certificate and retries, from 1 second up to 5 minutes apart. When the certificate expires unrenewed, calls answer `UNAVAILABLE` |
| Control plane refuses (`403`, `404`, `409`) | The host withdraws the certificate and closes the guest's connections |
| Certificates turned off, guest stopped or deleted | No more renewals; the host closes the guest's connections |
| Guest moves to another host | The placement generation rises. The new host makes a new key; the old host is refused |
| `strato-agent` restarts | Keys are only in memory, so every guest on the host gets a new key and certificate |
| Sandbox paused or snapshotted | The channel is closed first and reopened when the guest runs again |

In every case, a certificate that a client already fetched stays valid until it
expires.

## Forks

A checkpoint-forked sandbox is a new principal and must not inherit its source's
key. Three rules:

1. **A fork is a create.** It runs the sandbox create transaction under its own
   freshly drawn ID, so it gets its own `workload_registrations` row and SPIFFE
   ID and holds none of the bindings its source's principal holds. Nothing
   copies or re-points the source's row. A fork starts with certificates off.
2. **Nothing the host archives carries identity.** A checkpoint is
   `memory.snap`, `vmstate.snap`, `rootfs.ext4` and `config.img`, and the config
   drive, `launch` and `reidentify` carry a sandbox's *name* and a host↔guest
   liveness nonce, never a credential. `SandboxForkIdentitySafetyTests` pins
   each schema against a reviewed key list.
3. **Guest memory is fenced.** A checkpoint taken while a certificate was live
   holds its private key in `memory.snap`, and certificates cannot be revoked,
   so the only bound is expiry:
   - The hosting agent keeps, per sandbox, the latest `notAfter` it has ever
     delivered (`SandboxCredentialLedger`, durable under
     `<sandbox storage>/credential-records/`). It never moves back, so neither
     an agent restart nor a restore of older memory shortens it. The Workload
     API server calls `recordDelivery` before each certificate it writes, and
     sends nothing if that fails.
   - Capture reads it while the guest is paused and reports it with the
     snapshot's facts (`guest_credential_not_after`). The Unix epoch means "was
     handed none"; absence means "no record".
   - Fork admission, under the lineage lock and on the database clock, answers
     `409` with `Retry-After` until that instant has passed. With no record it
     refuses outright if the guest's control-protocol version could have
     carried a credential. Only versions 4 and 5 are known not to.
   - `reidentify` first closes any socket the checkpoint carried, and the agent
     opens the fork's channel only once it has succeeded, with a server created
     for the fork's ID.

Restore *in place* is unaffected: it is the same principal. The short default
lifetime for sandbox certificates keeps the wait short. If a sandbox can ever
move to another host, its ledger has to move with it.
