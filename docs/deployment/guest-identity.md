# Guest Identity

Strato can give a VM or sandbox its own SPIFFE certificate, so that the services
in it can prove who they are to each other over mutual TLS. Strato issues the
certificate, renews it, and serves it inside the guest on the standard SPIFFE
Workload API socket.

This page is for turning it on, watching it, and dealing with an incident. The
[architecture page](../architecture/guest-identity.md) explains how it works, and
[Key Service](./key-service.md) covers the server that holds the signing
keys.

::: info What has been tested
In December 2026, a VM and a sandbox on a real KVM host got their certificates
from a real control plane and key service. For the VM, that included a renewal,
turning certificates off and on, and a reboot. Not tested yet: live migration of
a guest with certificates, and ARM64 hosts.
:::

## What a guest gets

| | |
| --- | --- |
| Socket | `/run/spire/sockets/agent.sock` |
| VM name | `spiffe://org-<16 hex digits>.<platform domain>/vm/<VM ID>` |
| Sandbox name | `spiffe://org-<16 hex digits>.<platform domain>/sandbox/<sandbox ID>` |
| Trust bundle | The root certificate of its own organization, and no other |
| Lifetime | 1 hour for a VM, 15 minutes for a sandbox |

The API returns the name as `certificateSpiffeId` on the VM or sandbox. It is not
the same as `spiffeId`, which is in the platform's domain and names the guest in
[IAM](./iam.md) and in its JWTs.

Strato doesn't set `SPIFFE_ENDPOINT_SOCKET`. Clients that need it must be given
it, for a sandbox in the workload's environment:

```bash
SPIFFE_ENDPOINT_SOCKET=unix:///run/spire/sockets/agent.sock
```

The socket serves X.509 certificates and bundles. It doesn't serve JWTs: a VM
gets those from the [metadata service](../guide/instance-metadata.md), and turning
certificates off doesn't stop them.

### What it lets code in the guest do

- **Every process in the guest can use it.** So can anyone who can open its
  console, run a command in it, or change its user data. Don't run something you
  don't trust in a guest whose certificate matters.
- **It gives no access to Strato itself.** What it opens is up to the services
  that accept it.
- **Accept exact names, not a whole organization.** A service that trusts
  everything under `spiffe://org-…` trusts every guest that anyone in the
  organization creates.

## Before you turn it on

**In the control plane:** a running [key service](./key-service.md). An
organization's signing key is created the first time that certificates are turned
on for one of its guests, so take a backup right after that. A guest whose
project belongs to no organization can't have certificates.

**On the host:**

- An enrolled agent on release v0.1.3 or newer. The scheduler places a VM with an
  identity daemon only on agents that offer `workload/vm-guest-identity-v1`.
- For VMs, `/dev/vhost-vsock`. Load it with `modprobe vhost_vsock`, and at boot
  with a file in `/etc/modules-load.d/`.
- For sandboxes, Firecracker 1.16.2 or newer. With 1.16.0 and 1.16.1, the host
  can't reach a sandbox any more after it was stopped and started. Snapshots
  don't carry over between those versions and 1.16.2.

- For VMs, HTTPS access to `github.com`, once per release of the daemon. The host
  keeps the package and puts it on the setup disk of each VM that asks for the
  daemon. If the host has no internet access, put the package there yourself, as
  `/var/lib/strato/guest-daemons/v0.1.3/strato-guest-identity-x86_64.tar.gz` (or
  `-aarch64`), from the [release](https://github.com/samcat116/strato/releases/tag/v0.1.3).
  The agent uses it only if its checksum is right. Without a package from the
  host, the VM tries to download it itself at first boot.

**In the guest:**

| Guest | Needs |
| --- | --- |
| VM | QEMU, Linux on x86_64 or ARM64, cloud-init, systemd and Python 3. The VM needs no internet access |
| Sandbox | The guest image of release v0.1.3 or newer, on the host when the sandbox is created |

Leave the installer's `--enable-guest-identity` flag off. It enables SPIRE's
delegated identity API, which only `strato-agent spiffe-delegated-probe` uses and
which lets the agent read every identity on its host. Guest certificates don't
need it. To turn it off on a host that has it, run the installer again without it.

## Turn it on

### A VM

Turn it on when you create the VM. It can't be added later, so an existing VM has
to be created again.

- **Web:** tick **Install Strato identity daemon (SPIFFE certificates)**.
- **CLI:** `strato vm create --guest-identity …`
- **API:** `"guestIdentityEnabled": true`

This installs the daemon at first boot and turns certificates on. The daemon
isn't updated by itself afterwards.

### A sandbox

Turn it on after you create the sandbox: open **Access > Workload Identity**, pick
the sandbox under "No role and no certificate" (or search for it), and turn on
**Certificate**. An idle VM or sandbox is only listed after **Show them** or a
search. Or use the API:

```bash
curl -X PUT https://strato.example.com/api/sandboxes/<sandbox ID>/certificate-issuance \
  -H "Authorization: Bearer $STRATO_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"enabled": true}'
```

It needs the `sandbox:update` permission. A fork starts with certificates off,
whatever its source had.

### Check that it works

Look at the socket from inside the guest with any SPIFFE client, for example the
one that comes with SPIRE:

```bash
spire-agent api fetch x509 -socketPath /run/spire/sockets/agent.sock
```

It prints the guest's name and when its certificate expires. Don't add `-write`,
which saves the private key to disk.

## Turn it off

Turn off **Certificate** for the VM or sandbox under **Access > Workload Identity**,
or make the same call with `false`:

```bash
curl -X PUT https://strato.example.com/api/vms/<VM ID>/certificate-issuance \
  -H "Authorization: Bearer $STRATO_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"enabled": false}'
```

The host stops serving the certificate within moments and closes the guest's
connections. A host that can't reach the control plane goes on until the
certificate expires. Turning it on again brings the same name back.

::: danger Turning it off doesn't revoke anything
A program that already has the certificate and its key can use them until the
certificate expires. There is no revocation list. That is at most an hour for a
VM and 15 minutes for a sandbox, unless you changed the lifetimes. If you can't
wait, remove the name from the services that accept it.
:::

The same holds for everything else that ends a certificate:

| What happens | Strato's side | Certificates already handed out |
| --- | --- | --- |
| Turned off, stopped or deleted | No more renewals, and the host stops serving it. A stopped guest gets a new one when it starts | Valid until they expire |
| Moved to another host | The new host gets a new key, and the old host is refused | The old one is valid until it expires |
| Project moved to another organization | Stops until you turn it on again, then under a new name | Valid until they expire |
| `strato-agent` restarts | Every guest on the host gets a new key and certificate | Valid until they expire |
| Host's agent [forced offline](#a-host-is-compromised) | No more renewals for any guest on it. The host stops serving each certificate when its renewal is refused | Valid until they expire |
| Host unreachable | It can't renew, but goes on serving what it has | Valid until they expire |
| Restored in place from a snapshot | Continues with the same name | A restored guest may hold a key from the time of the snapshot |

### Snapshots and forks

The memory of a running guest holds its private key, so a snapshot of that memory
does too. A sandbox can therefore be forked only when the last certificate that
the snapshot could hold has expired. Until then, the API answers `409` with a
`Retry-After` header. Wait and try again. A sandbox that never had certificates
can be forked at once.

If the answer says that the snapshot has no record of whether its guest held a
credential, waiting won't help. Take a new snapshot.

Checkpoints of a VM include its memory as well, and some clients, such as
`spiffe-helper`, write the key to a disk. Treat both as secret until the
certificate has expired.

### Change the lifetimes

| Guest | Compose | Helm | Default |
| --- | --- | --- | --- |
| VM | `GUEST_CERTIFICATE_TTL` | `keyService.certificateTTLSeconds.vm` | 3600 |
| Sandbox | `GUEST_SANDBOX_CERTIFICATE_TTL` | `keyService.certificateTTLSeconds.sandbox` | 900 |

Both are in seconds, from 300 to 86400. A shorter lifetime shrinks the window
after an incident. It also shrinks how long guests last when the control plane or
key service is down, since a certificate is renewed at about half its life. By
default at least 24 minutes are left for a VM, and 6 for a sandbox.

## Let other services take a VM's token

A VM gets [JWTs](../architecture/guest-identity.md#jwt-svids) from the metadata
service. A service that takes OpenID Connect tokens can check them itself. It
needs three things:

- **The issuer**, which each token names in `iss`:
  `https://<Strato>/api/public/identity`. The service reads
  `/.well-known/openid-configuration` below that URL and finds the public keys
  from there, so it must reach Strato over HTTPS and trust its certificate.
- **An audience** that you pick for the service and add to
  `GUEST_IDENTITY_AUDIENCES`.
- **The subject**: the VM's registration ID, `spiffe://<trust domain>/...`. Accept
  only the ones that you mean. Every VM of the installation has the same issuer,
  whichever organization it is in, because they share one trust domain.

Compose and the Helm chart set the issuer from `BASE_URL` and `strato.baseUrl`.
To use another URL that leads to the control plane, set `SPIFFE_JWT_ISSUER` in
`.env`, or `spire.jwtIssuer` in the chart. It has to end in
`/api/public/identity`. Changing it applies to new tokens at once, and services
that know the old one refuse them.

### Change an existing installation to RSA keys

Tokens are signed with RSA keys (`RS256`), because a Ceph Object Gateway takes no
others. An installation from before that signed with an elliptic-curve key
(`ES256`), and SPIRE keeps the key it has until its next rotation, up to a week
with the default settings. Strato takes both all the time. To change at once, once
SPIRE runs with the new settings:

```bash
# Kubernetes: kubectl exec <release>-spire-server-0 -- /opt/spire/bin/spire-server ...
docker compose exec spire-server spire-server localauthority jwt prepare \
  -socketPath /tmp/spire-server/private/api.sock
```

Wait five minutes, so that everything that checks tokens has read the new key.
Then sign with it, using the ID that the first command printed:

```bash
docker compose exec spire-server spire-server localauthority jwt activate \
  -socketPath /tmp/spire-server/private/api.sock -authorityID <ID>
```

If a service outside Strato takes only `ES256`, let it take `RS256` first.

## Watch it

**Metric:** `strato_guest_certificates_total`, with the labels `guest` (`vm` or
`sandbox`) and `outcome`. `issued` counts successes. The others are reasons for a
refusal, listed [below](#why-the-control-plane-refuses). Each host also reports how
its guests' certificates are doing. The
[runbook](./observability.md#guest-certificates-are-failing) uses both to tell
a failure of the key service, one organization's key, one host and one guest apart.

**Audit events:** `identity.guest_svid_minted` and `identity.guest_svid_refused`,
with the agent, the name and the reason, but never the key or the certificate. A
renewal that ends like the last one isn't recorded. Other events tell when
certificates were turned on or off, when a move or a deletion ended them, and when an
organization got a new key: see the
[audit log](./audit-logging.md#guest-identity). To see those of one guest:

```bash
curl -G https://strato.example.com/api/audit-events \
  -H "Authorization: Bearer $STRATO_API_KEY" \
  -d resourceType=virtual_machine -d resourceID=<VM ID>
```

Use `resourceType=sandbox` for a sandbox.

**The VM's daemon:** the VM's page shows it as **Identity daemon**, and so does
`strato vm get`.

| State | Meaning |
| --- | --- |
| Connected | The daemon runs and reaches its host. It says nothing about certificates: they can still be off |
| Absent | The daemon isn't connected. Also normal during the first boot, and for a minute after `strato-agent` restarts |
| Incompatible | The daemon and the agent don't speak the same version |
| Unknown | The host hasn't reported for 90 seconds |

## Find a problem

Start inside the guest, with the
[command above](#check-that-it-works). What it says tells you where to look:

| In the guest | Meaning | Look at |
| --- | --- | --- |
| `no such file or directory` | VM: the daemon isn't installed. Sandbox: certificates are off, or its guest image is too old | [The VM's daemon](#daemon-in-the-vm), or the agent's log |
| `Unavailable … it is being issued` | The host has no valid certificate yet, or the last one expired | [The agent's log](#agent-log-on-the-host) |
| `Unavailable … error reading server preface`, or `PermissionDenied` | Certificates are off, the guest isn't placed on this host, or the VM's daemon can't reach the host | Whether it is turned on, then the VM's daemon |
| `Unimplemented` | The client asked for a JWT | Use the metadata service |
| `InvalidArgument` | The client didn't send the header `workload.spiffe.io: true` | Use a standard SPIFFE library |
| It worked, but the other side refuses the certificate | The other side has the wrong root, or accepts another name | Its bundle, and `certificateSpiffeId` |

### Daemon in the VM

```bash
systemctl status strato-guest-identity.socket strato-guest-identity.service
journalctl -u strato-guest-identity
```

| Log line | Meaning |
| --- | --- |
| `connected to the host identity service` | Healthy |
| `host identity service unreachable` | The agent isn't running, or the host has no working vsock |
| `host refused the identity channel: Disabled` | Certificates are off |
| `… NotPlaced` | The host doesn't consider this VM its own, for example during a move |
| `… UnsupportedVersion` | The daemon and the agent are too far apart. Upgrade the agent, or create the VM again to get the current daemon |
| `… Busy` | Too many open connections. A guest can have 31 clients at once |

If there is no such unit, the installation failed at first boot. The reason is in
`/var/log/cloud-init-output.log`. Usually the image has no Python 3 or systemd, or
the host couldn't provide the package (its agent logs `This host doesn't have the
package of a VM daemon`) and the VM couldn't reach `github.com` either.

The installation runs only once. To repeat it, stop and start the VM in Strato,
which puts the package on its setup disk, then run this in the VM:

```bash
sudo sh /var/lib/cloud/instance/scripts/strato-guest-identity-install.sh
```

This also repairs a VM from before the host provided the package, once its host's
agent is updated: cloud-init fetches the current installer from the metadata
service at every start, and replaces the one in that folder. If instance metadata is off for that VM, its setup disk is never
rewritten, so create the VM again or give it access to `github.com`.

If another program already owned the socket, such as a SPIRE agent in the image,
the installer leaves its own units disabled.

### Agent log on the host

On the host, `journalctl -u strato-agent`:

| Log line | Meaning |
| --- | --- |
| `Obtained a guest certificate`, `Renewed a guest certificate` | Healthy |
| `Could not obtain a guest certificate` | It retries by itself, at least every few minutes. `servingUntil` says how long the guest is still fine |
| `Guest identity expired before it was renewed` | The guest has no certificate now |
| `Guest identity withheld` | The control plane said no. `not_placed` means that the guest is stopped, deleted or on another host. `disabled` means that certificates are off, its project moved to another organization, or this agent is forced offline |
| `Cannot listen for VM guest identity connections yet` | `/dev/vhost-vsock` is missing. Load the module |
| `This sandbox's guest is too old to receive an identity` | Update the sandbox guest image on the host, then create the sandbox again |
| `Could not switch the sandbox identity channel yet` | The sandbox didn't answer. It retries |
| `Withholding a guest identity that could not be recorded` | The host can't write to its sandbox storage. Check for a full disk |

### Why the control plane refuses

The metric's `outcome`, and the audit event's `reason`. `signer_unavailable`,
`rate_limited`, `no_client_certificate` and `unauthenticated` appear only in the
metric, since they say nothing about a guest:

| Reason | What to do |
| --- | --- |
| `signer_unavailable` | Check the [key service](./key-service.md#when-it-is-down). If it is up and only one organization is affected, that [organization's key](#after-an-organization-gets-a-new-key) is probably gone |
| `issuance_disabled` | Certificates are off for this guest |
| `identity_revoked` | Its registration was deleted, which is [permanent](#one-guest-is-compromised) |
| `not_placed_here`, `stale_placement` | Normal for a moment during a move. If it goes on, a host is still running a guest that lives elsewhere now |
| `not_running` | Normal while a guest stops |
| `organization_mismatch` | The project moved to another organization. Turn certificates off and on again |
| `guest_not_found` | The guest was deleted |
| `no_client_certificate`, `unauthenticated`, `unknown_agent` | The agent couldn't prove who it is, or it is forced offline or deregistered. Check its [enrollment](./agents.md) and SPIRE agent. If you don't know the caller, treat it as an attack |
| `rate_limited` | One agent asks far too often |
| `invalid_request` | The agent and the control plane are too far apart in version |

### When you create or change a guest

| Answer | Meaning |
| --- | --- |
| `503` | The key service isn't set up or can't be reached |
| `409` | The guest is being deleted, its identity was revoked, or its project belongs to no organization |
| `No eligible agent can install the identity daemon in a VM` | Upgrade the agents |
| `No eligible QEMU agent can provide virtio-vsock` | Load `vhost_vsock` on a host |

## In an emergency

Start with the smallest step that covers the problem. In every case, certificates
that are already out stay valid until they expire, so also change the services
that accept them.

### One guest is compromised

1. [Turn its certificates off.](#turn-it-off)
2. Remove its name from the services that accept it.
3. Keep the guest for the investigation, or delete it. A new guest gets a new
   name.

To make sure that nobody turns them on again, a system administrator can delete
the guest's registration, with **Revoke Identity** on the Workload Identity page
or the calls below.

::: danger
This can't be undone. The guest never gets a certificate or a JWT again, and its
role bindings in Strato are deleted too.
:::

```bash
# spiffeId, not certificateSpiffeId
curl -G https://strato.example.com/api/workload-registrations \
  -H "Authorization: Bearer $STRATO_API_KEY" \
  --data-urlencode "spiffeId=<the guest's spiffeId>"

curl -X DELETE https://strato.example.com/api/workload-registrations/<registration ID> \
  -H "Authorization: Bearer $STRATO_API_KEY"
```

Turn certificates off first. Unlike that, deleting the registration doesn't
notify the host, which can take up to a minute to notice.

### A host is compromised

The host holds the keys of every guest on it.

1. Hold its agent offline. From then on, the control plane refuses it
   certificates and JWTs for all of its guests, and gives it no new ones:

   ```bash
   curl -X POST https://strato.example.com/api/agents/<agent ID>/actions/force-offline \
     -H "Authorization: Bearer $STRATO_API_KEY"
   ```

2. Remove the names of its guests from the services that accept them, at least
   until the last certificate has expired.
3. Create the guests again on another host. They get new names.
4. Don't resume the agent. Reinstall the host and enroll it as a new one.

### A signing key is compromised

Whoever has the key can make a certificate for any name in the organization. The
only remedy is a new key, which interrupts mutual TLS in the whole organization.
Sign in to the key service [as `operator`](./key-service.md#sign-in) and
delete the old one:

```bash
bao delete guest-pki/issuer/org-<organization ID>
bao delete guest-pki/key/org-<organization ID>
```

The organization ID is in lowercase here. Then
[bring the new key into use](#after-an-organization-gets-a-new-key), and take a
backup of the key service. Older backups contain the compromised key.

### After an organization gets a new key

This applies after a compromise, and also when the key service's data was
[lost](./key-service.md#if-the-data-is-lost).

1. Turn certificates off and on again for one guest of the organization. This
   creates the new key. Until then, renewals fail.
2. Restart `strato-agent` on every host that runs guests of the organization. The
   guests themselves keep running.
3. Read the new root certificate, which is public, and give it to every service
   outside Strato that checks these certificates. Remove the old one there.

   ```bash
   bao read -field=certificate guest-pki/issuer/org-<organization ID>
   ```

Without step 2, guests change over one by one as they renew, within 36 minutes
for VMs and 9 for sandboxes by default. In that time, a guest that has changed
and one that hasn't refuse each other, because each trusts only one root.

### The key service or control plane is down

Nothing to do for the guests at first: they keep their certificates for at least
24 minutes (VMs) or 6 minutes (sandboxes). Bring the service back, and the agents
catch up by themselves within about 5 minutes. Don't restart `strato-agent` in
the meantime. It keeps the keys only in memory, so its guests would be left
without a certificate.
