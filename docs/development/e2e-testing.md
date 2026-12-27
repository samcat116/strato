# End-to-end testing on a single host

Most Swift package tests need no running services. Control-plane tests are the
exception: they require PostgreSQL and clone a migrated template database per
test, as described in [local development](./local-development.md). This page
covers the full-system check: standing up a real control plane, attaching a
real hypervisor agent, and booting a real VM — the only way to catch bugs that
live in the seams between the control plane, the proxy, SPIRE, OVN, and QEMU.

Two scripts do the work:

| Script | Runs as | What it does |
| --- | --- | --- |
| `deploy/compose/e2e-up.sh` | you | Stack, admin key, node enrollment, fixtures, smoke test |
| `deploy/compose/e2e-agent.sh` | **root** | The node-side `spire-agent` + `strato-agent` |

The split exists because the agent must run as root — the SPIRE workload entry
`e2e-up.sh` provisions carries the default selector `unix:uid:0`, so a non-root
agent never gets an SVID and the control plane refuses it. (The default comes
from `SPIRE_AGENT_SELECTORS`; if your deployment overrides it, adjust to match.)

## Prerequisites

- Docker with the Compose plugin, and `deploy/compose/.env` (run `./setup.sh` once).
- KVM (`/dev/kvm`), plus OVS and OVN running, for `network_mode = "ovn"`.
- A readable x86_64 Ubuntu cloud image in QCOW2 format and a matching hypervisor
  host; the setup script currently seeds images as `x86_64`. Use an image with
  serial console output and the virtio-balloon
  driver for the console and guest-boot checks below. Set `GUEST_IMAGE` to its
  absolute path before setup; without it, the script skips image seeding and
  prints an unusable `<image>` placeholder in the VM creation payload.
- Swift 6.4 or later, as required by the package manifests. If your default
  `swift` is older:

  ```bash
  swiftly run +6.4.0 swift build --package-path agent
  ```

- `spire-agent` on the host, and an agent config at `/etc/strato/config.toml`.
  The scripts only check that the file exists — a wrong `control_plane_url`
  presents as an agent that starts cleanly and never registers, which is
  exactly the failure this page exists to prevent. A minimal one:

  ```toml
  control_plane_url = "wss://<host>:8443/agent/ws"
  network_mode = "ovn"          # or "user" for macOS / no-SDN hosts

  [spiffe]
  enabled = true
  trust_domain = "strato.local"
  workload_api_socket_path = "/var/run/spire/sockets/workload.sock"
  source_type = "workload_api"
  ```

  The host and port must match `EXTERNAL_HOSTNAME` in `deploy/compose/.env`,
  and the trust domain must match the SPIRE server's.

## Building from source

`docker-compose.yml` pins `image:` to GHCR tags, so a build only happens if an
override supplies `build:`. Put this in an untracked
`deploy/compose/docker-compose.override.yml`:

```yaml
services:
  control-plane:
    build: {context: ../.., dockerfile: control-plane/Dockerfile}
    pull_policy: never
  frontend:
    build: {context: ../../control-plane/web, dockerfile: Dockerfile}
    pull_policy: never
  # Shares the control-plane image tag. Without this it pulls GHCR :main and
  # seeds your deployment with a different build than the one under test.
  bootstrap:
    pull_policy: never
```

A cold build takes roughly 35 minutes, dominated by compiling dependencies. Run
it in the background.

## The loop

```bash
cd deploy/compose
export GUEST_IMAGE=/absolute/path/to/ubuntu-cloud-image.qcow2
./e2e-up.sh                         # build and set up, preserving volumes
```

It prints the command to run as root, then waits for agent registration. Use
available root access, or hand the command to the operator if a password is
required:

```bash
sudo RUN_DIR=<printed by e2e-up.sh> bash deploy/compose/e2e-agent.sh start
```

`sudo` does not forward the environment, so `RUN_DIR` has to be passed on the
command line — `e2e-up.sh` prints the whole invocation with it already filled
in, so copy that rather than typing it.

When it finishes you get an org, project, site (with its network controller
assigned), a network, a guest image, and a 16/16 smoke test.

Useful variants:

```bash
./e2e-up.sh --fresh                 # DESTRUCTIVE: wipe volumes and rebuild
./e2e-up.sh --no-build              # reuse existing images
./e2e-up.sh --api-key sk_...        # DB already has users; supply your own key
./e2e-up.sh --stage stack           # stop once the stack is healthy
./e2e-up.sh --down                  # stop the stack, keep volumes
```

`--fresh` needs authorization to discard the deployment data, including users
and passkeys. After that reset, the script prints an agent `reset` command
instead of `start` to clear state tied to the old SPIRE CA. Rebuilding source
alone does not require deleting volumes.

Stages run in order — `stack → key → enroll → agent → fixtures → smoke` — and
the whole script is idempotent, so re-running it reuses whatever already exists.
It also repairs partial SPIRE resets: an unusable control-plane-side identity is
regenerated automatically, while an offline host agent that trusts a replaced
CA gets fresh SPIRE credentials without changing its control-plane registration
or workload placements. The script prints `e2e-agent.sh identity-reset`, which
clears only the cached SPIRE identity and preserves local VM state.

## Booting a VM

`e2e-up.sh` prints a ready-to-paste create call.

Lifecycle endpoints (create/start/stop/delete, plus VM pause/resume/resize) are
**level-triggered**, not job-queue style. They return **202 Accepted** with
`{resource, targetGeneration, mutationId}` — there is no operation object to
poll, and no "already pending" 409, because overlapping writes to desired state
are safe by construction.

To wait for one, refetch the resource and read its `conditions`:

```json
{"targetGeneration": 2, "observedGeneration": 2, "converged": true}
```

- **done** ⇔ `converged`, at or past the `targetGeneration` you were handed
- **failed** ⇔ `degraded.sinceGeneration == targetGeneration`

Exactly one of the two ever holds: a failure recorded at the target generation
makes `converged` false (STR-191). A `degraded` naming an *older* generation is
a failure a newer mutation is already retrying, and it can stand alongside a
converged resource — which is why the comparison is by generation, not presence.
A failure leaves the conditions once the agent has applied the rollback, often
within a second, so check for one with `GET /api/operations/{mutationId}`, which
keeps it (STR-460).
"Failed" here means an attempt was refused or failed, not necessarily that the
agent stopped trying: a reported capacity or host-state block remains degraded
while level-triggered syncs retry it, then clears to converged when the block
lifts without requiring a new generation.

Prefer that over `status` alone. VMs are still created in `Created` rather than
running, so start them explicitly with `POST /api/vms/{id}/start`.

### Full lifecycle acceptance

For a full VM E2E check, create and start a VM, confirm guest boot evidence
and serial console access as described below, then stop and start it again,
waiting for each target generation. Delete it and poll the operations façade
for the verdict. Verify that the VM's QEMU process, OVN logical switch port,
TAP, and directory under `/var/lib/strato/vms` are gone on the relevant host.
Record the tested backend and any checks it cannot support.

Use the agent log at `$RUN_DIR/strato-agent.log` and `resource_events` for
mutation evidence. The setup smoke test alone does not establish this lifecycle.

### Live vCPU shrink contract

`deploy/compose/vcpu-shrink-test.sh` exercises STR-241 and STR-248 on the
libvirt agent host. It starts a 2-vCPU VM, checks that API convergence agrees
with `virsh vcpucount --live`, proves a running 2→1 request is rejected without
changing either result, then stops and resizes the VM. Before restarting, it
waits for the resize generation and verifies `virsh vcpucount --config` reports
one persistent vCPU. It then starts the VM and checks the live and API surfaces
again at one vCPU. The Ubuntu boot volume is 10 GiB so a normal cloud image has
usable boot capacity:

```bash
sudo deploy/compose/vcpu-shrink-test.sh \
  --origin "$ORIGIN" --api-key "$(cat "$KEY_FILE")" \
  --project "$PROJECT_ID" --network "$NET_ID" --image "$IMAGE_ID"
```

Run it as an account that can read `qemu:///system`; the script deletes its VM
on exit. Running vCPU shrink is intentionally not pending-reboot state: the API
returns `422` and tells the caller to stop, resize, and start the VM.

### Live QEMU memory growth contract

`deploy/compose/memory-growth-test.sh` exercises STR-301 on the libvirt agent
host. It starts a VM at 512 MiB with a 1 GiB ceiling, verifies the live
virtio-mem device initially requests no headroom, grows the running VM to 1 GiB,
then verifies both the live libvirt device and the API's observed generation:

```bash
sudo deploy/compose/memory-growth-test.sh \
  --origin "$ORIGIN" --api-key "$(cat "$KEY_FILE")" \
  --project "$PROJECT_ID" --network "$NET_ID" --image "$IMAGE_ID"
```

Run it as an account that can read `qemu:///system`; the script deletes its VM
on exit.

### Sandbox suspension (STR-312)

`deploy/compose/sandbox-suspend-test.py` exercises suspended sandboxes on a
Firecracker agent host. It starts a sandbox whose main process fills an
in-memory ballast and ticks a counter, then suspends it with
`POST stop {"suspend": true}`. It requires verified, VMM-destroyed evidence from
the API, and then checks the host itself: no Firecracker process may remain for
the sandbox, and its cgroup must be gone or hold no memory. With `--quota`, it
also checks that the reserved memory dropped by the sandbox's grant while the
sandbox count stayed the same. `POST start` must then restore the same kernel
boot, the same workload PID, a counter that continued from where it stopped,
and an unchanged ballast hash. The quota reservation must also return.

`--restart-agent-command` restarts the agent while the sandbox is suspended.
`--burst N` suspends N more sandboxes and starts them all at once. It reports
p50/p95/p99 restore latency both as the client saw it, which includes queueing
for a restore permit, and as the agent reported it. It also samples the agent's
suspension journal to find the most restores in flight, which must not exceed
`--restore-cap`. The script paces its API calls with `--api-rate` (default 4 per
second) to stay under the control plane's per-caller limit, 300 per minute by
default, and retries a 429 after `Retry-After`. Client latency is therefore only
as fine as that polling; the agent's figure is exact:

```bash
sudo deploy/compose/sandbox-suspend-test.py \
  --origin "$ORIGIN" --api-key "$(cat "$KEY_FILE")" \
  --project "$PROJECT_ID" --quota "$QUOTA_ID" \
  --strato "$PWD/cli/.build/debug/strato" \
  --restart-agent-command "systemctl restart strato-agent" \
  --burst 10 --report /tmp/str312.json
```

Run it as root on the agent host. It uses the CLI only for guest exec, and it
deletes its sandboxes on exit unless you pass `--keep`. The CLI trusts only the
system certificate store, so a control plane behind a private CA needs that CA
installed there; `--ca-file` covers only the script's own API calls. The script
checks that the CLI can reach the control plane before it creates anything. The default image is
`docker.io/library/busybox:latest`. Pass `--network` to test a sandbox with a
NIC, which also covers the isolated shadow TAP used during checkpoint
validation.

### QEMU block policy, TRIM, and multiqueue

STR-269 needs a guest with the Strato guest agent plus `fio` and `fstrim`, and
it needs host-side allocated-byte evidence for both local files and RBD. The
complete cold/hot/re-adoption check, TRIM commands, multiqueue proof, and
cache-mode comparison matrix live in
[QEMU block policy validation](../operations/qemu-block-policy-benchmark.md).
Keep the default `conservative` until that benchmark evidence has been
captured and reviewed.

### Volume I/O-limit contract

`deploy/compose/volume-io-limits-test.sh` exercises STR-270 on the libvirt
agent host. It attaches a capped volume before boot, runs 60-second `fio`
samples after a 10-second ramp, and requires the measured rate to stay within
10% of each ceiling. It then raises and lowers both IOPS and bandwidth on the
running VM, checking the API applied echo and libvirt's live and persistent
domain definitions at every step. Finally it restarts the agent, reboots the
VM, and hot-detaches and reattaches the volume, with another `fio` sample after
each transition:

```bash
sudo deploy/compose/volume-io-limits-test.sh \
  --origin "$ORIGIN" --api-key "$(cat "$KEY_FILE")" \
  --project "$PROJECT_ID" --network "$NET_ID" --image "$IMAGE_ID" \
  --restart-agent-command "systemctl restart strato-agent"
```

The image must contain the Strato guest agent and `fio`, and the API key must
include `vm:runCommand`. The script is deliberately a real-host test:
it needs KVM and permission to inspect `qemu:///system` and restart the agent.
It deletes its VM and data volume on exit.

One carve-out keeps the older machinery:

- **Delete** is the one mutation whose success is the resource's *absence*, so
  conditions cannot report it. Poll the compatibility façade
  `GET /api/operations/{mutationId}` instead. Past its deadline a delete reads
  `pending`, not `failed` — a slow teardown is not a failed one.

### Confirming the guest actually booted

`status: Running` only means the hypervisor process started. For proof the guest
kernel is alive, look for `guestMemoryUsedBytes` together with a recent
`guestMemoryStatsAt` — those come from virtio-balloon `guest-stats`, which only
report once the guest binds the balloon driver.

`observedAddresses` stays empty unless the guest runs `qemu-guest-agent`.
Cirros does not ship one.

### Serial console

```
GET /api/vms/{ID}/console      (WebSocket, needs `vm:viewConsole` in the key restriction)
```

The VM id in that path must be **uppercase** — the agent's `managedVMs` map is
case-sensitive, and a lowercase id resolves to "Hypervisor service not
available".

Not every image talks to the serial port. Cirros under UEFI/OVMF puts no getty
on `ttyS0`, so its console is silent even though the VM booted fine. The Ubuntu
cloud images do, and show the whole boot including cloud-init.

## Traps

**Compose volumes are named after the directory.** The project is `compose`, so
volumes are `compose_postgres_data`, not `strato_*`. `docker volume ls | grep
strato` finds nothing and will convince you the database is fresh when it is
not.

**`bootstrap` only works on an empty database.** It refuses once any user
exists. On a dirty database, export `STRATO_API_KEY` with a key minted in the UI
under **Access → API Keys**, or start over with `--fresh`.

**Pass `--admin-email` if you want to use the UI.** Without it, `bootstrap`
seeds a headless admin that has no passkey and cannot log in, and it spends the
first-user-becomes-admin slot — so a passkey you register in the browser
afterwards gets no privileges at all: no projects, and the admin-only nav items
stay hidden (they are gated on `isSystemAdmin`). With it, you get a one-time
claim link to enrol a passkey against a real admin account:

```bash
./e2e-up.sh --fresh --admin-email you@example.com
```

To rescue a deployment that is already in that state, promote an existing
account:

```bash
docker compose run --rm bootstrap grant-platform-admin --email you@example.com --claim
```

**A `down -v` rotates the SPIRE CA.** The node's cached SVID in
`/var/lib/spire/agent` was issued by the old CA; `spire-agent` will try to
re-attest with it and silently ignore the fresh join token. `e2e-agent.sh reset`
clears it. It also clears `/var/lib/strato/vms`, whose VMs the new control plane
has never heard of and would otherwise report as orphans.

The same mismatch can occur after only some Compose volumes are removed. On the
next run, `e2e-up.sh` compares the saved host bootstrap bundle with the current
server roots. If an offline registration has no root in common, it keeps that
registration and its workload placements, restores its SPIRE entry, mints a new
join token, and prints `identity-reset` rather than `start`. That action removes
only `/var/lib/spire/agent`; it does not touch `/var/lib/strato/vms`. The setup
also verifies Envoy's certificate against the current SPIRE bundle and
regenerates the disposable control-plane SPIRE agent identity volume when that
sidecar retained an SVID from the replaced CA.

**`reset` refuses on a managed hypervisor node.** It deletes
`/var/lib/spire/agent` and `/var/lib/strato/vms`, which are the same paths
`deploy/agent/install.sh` manages on a real node — so it stops outright when
systemd is running the `strato-agent` unit, or has it enabled to start at the
next boot. Clear that deliberately if you mean it:

```bash
systemctl disable --now strato-agent
```

A unit file that is merely *present* while disabled and inactive is treated as
a leftover from an earlier `install.sh` run: `reset` warns and continues, since
the confirmation prompt already gates the deletion. Remove the dead unit with
`rm /etc/systemd/system/strato-agent.service && systemctl daemon-reload` to
silence the warning.

**`reset` also refuses while guests are live on those paths**, whatever systemd
thinks. It looks for processes whose command line references
`/var/lib/strato/vms` — QEMU, Firecracker, and the jailer, whose chroot is under
the same tree — and stops with their pids rather than deleting disks out from
under them. Hypervisor processes outlive the agent by design, so `systemctl
disable --now strato-agent` alone does not make the tree safe to remove. This is
also the only half of the guard that engages on the non-systemd hosts
`install.sh` supports. Stop the guests first, or remove the paths by hand if you
know they are already dead.

**The site needs a network controller.** Without
`networkControllerAgentId` on the site, nothing authors the OVN logical
switches and VMs hang in create. `e2e-up.sh` sets it once an agent is online.

**List endpoints do not share a shape.** `/api/projects` returns a bare array;
sites, networks, agents and VMs return `{items, total, limit, offset}`.

## Tearing down

```bash
cd deploy/compose
sudo RUN_DIR=<same as setup> bash e2e-agent.sh stop
./e2e-up.sh --down          # keep volumes
docker compose down -v      # discard everything
```
