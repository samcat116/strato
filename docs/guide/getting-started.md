# Getting Started

This guide takes you from nothing to a running Strato install with a
hypervisor enrolled and your first VM booted. Both deployment paths generate
secrets on first install. A working browser
login is the first checkpoint; running workloads also requires a Linux agent,
compatible images, and networking. For production, follow the deployment
guide for TLS, durable storage, identity endpoints, and upgrades; the commands
below are an initial setup, not a production acceptance test.

(For hacking on Strato itself, see
[Local Development](/development/local-development) instead.)

## Choose a path

| | Best for | Details |
|---|---|---|
| **Docker Compose** | A single host, trying Strato out | [Docker Compose guide](/deployment/docker-compose) |
| **Kubernetes (Helm)** | Clusters, HA control plane | [Kubernetes guide](/deployment/kubernetes) |

## Prerequisites

### Control plane

- **Docker Compose** — Docker Engine with the Compose plugin, on a single host
- **Kubernetes (Helm)** — a cluster (minikube, kind, or managed) and Helm v3+

### Hypervisor hosts (agents)

VMs run on agents, which can be the same machine as the control plane or
separate hosts.

#### Linux (production)

- KVM kernel module (`/dev/kvm` access)
- Outbound connectivity to the control plane — agents dial out; no inbound
  ports are needed on the hypervisor

The enrollment install script (below) installs everything else the agent
needs: QEMU (`qemu-system-x86`, `qemu-utils`), the client-only Ceph RBD tools
(`ceph-common`), libvirt (11.5+),
OVN/OVS chassis packages (`ovn-host`, `openvswitch-switch`), and
swtpm/OVMF for Windows guests. Hypervisors run only the OVN chassis side;
the per-site NB/SB/northd central runs separately (see
`deploy/ovn-central/`).

Libvirt 11.5 is the local-disk QEMU floor. QEMU with project-namespaced RBD
needs libvirt 11.6+; Firecracker clients that map RBD through krbd do not need
libvirt.

#### macOS (control-plane and client development only)

- macOS 15.0 or later
- QEMU utilities: `brew install qemu`
- Xcode Command Line Tools

The agent has no macOS hypervisor driver and cannot host VMs or sandboxes.
Use macOS for control-plane, CLI, and simulation-mode development only.

## Installation

### Docker Compose

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/compose
./setup.sh            # generates .env with strong random secrets
docker compose up -d
```

Visit `http://localhost`. Database migrations run automatically.

For a real hostname, run `./setup.sh --hostname strato.example.com` instead
and terminate TLS in front of the proxy — WebAuthn requires HTTPS for
anything other than `localhost`. See the
[Docker Compose guide](/deployment/docker-compose).

### Kubernetes (Helm)

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/helm/strato-control-plane
helm dependency build
helm install strato . \
  --set image.repository=ghcr.io/samcat116/strato-control-plane \
  --set frontend.image.repository=ghcr.io/samcat116/strato-frontend \
  --set image.tag=main --set frontend.image.tag=main

# In another terminal (the UI is served by the frontend service):
kubectl port-forward service/strato-strato-control-plane-frontend 8080:3000
```

The chart defaults to local image names; the overrides above select published
images. Pin matching immutable tags for reproducible deployments. The frontend
port-forward provides browser access only: external agents still need the
separate mTLS and SPIRE routes described in the Kubernetes guide.

Visit `http://localhost:8080` (use this exact hostname and port for the default
WebAuthn origin). Credentials are auto-generated into the
`strato-strato-credentials` secret and reused across upgrades. For production
values (Gateway exposure, TLS, WebAuthn hostname), see the
[Kubernetes guide](/deployment/kubernetes).

## First login

1. Click **Register** and enter a username, email, and display name
2. Click **Create Passkey** and follow your browser's prompts (Touch ID,
   security key, etc.)
3. **The first registered user automatically becomes the system
   administrator** — register yourself before exposing the URL to others, or
   turn off [self-registration](/deployment/overview#self-registration)
   altogether and create the rest of your users by invitation
4. Complete onboarding to create your organization

## Install the CLI

`strato` is a single binary that drives the same API the UI uses — VMs,
sandboxes, volumes, images, networks, projects, and quotas from a terminal.
It is optional; everything in this guide can also be done in the browser.

### Homebrew (recommended on macOS)

```bash
brew install stratocloud/strato/strato
```

The formula installs the released binary — nothing is compiled — and
`brew upgrade` picks up each new stable release. macOS builds are Apple
Silicon only.

The same tap works under Homebrew on Linux (x86_64 and arm64), with one
caveat: only the Swift runtime is statically linked, so the binaries still
link the host's glibc and are built on current Ubuntu (24.04 for arm64). A
distribution older than that will not run them, even though Homebrew itself
supports it.

### Direct download

Every release also publishes a CLI-only tarball per platform
(`strato-cli-macos-arm64`, `strato-cli-linux-x86_64`,
`strato-cli-linux-arm64`), each with a `.sha256` sidecar:

```bash
base=https://github.com/samcat116/strato/releases/latest/download
curl -fsSLO "$base/strato-cli-macos-arm64.tar.gz"
curl -fsSLO "$base/strato-cli-macos-arm64.tar.gz.sha256"
shasum -a 256 -c strato-cli-macos-arm64.tar.gz.sha256
tar xzf strato-cli-macos-arm64.tar.gz
sudo install strato /usr/local/bin/strato
```

(On Linux, `sha256sum -c` instead of `shasum -a 256 -c`.)

### Sign in

```bash
strato login --server https://strato.example.com
strato vm list
```

`login` opens your browser to approve the device code and stores the token
per context, so `strato context` can switch between control planes.

See [CLI workflows](./cli.md) for VM and sandbox setup, diagnostics and administration, and [storage from the CLI](./cli-storage.md) for images, volumes and snapshots.

### List resources

The CLI follows all pages by default for VMs, migrations, sandboxes, sandbox
snapshots, volumes, images, networks, agents, quotas, DNS zones and DNS records.
Use `--offset` to skip results and `--limit` to cap the total returned across
pages. With `-o json` the command prints one array after all requests succeed.

```bash
strato vm list --org <organization-id> --offset 50 --limit 25 -o json
strato volume list --project <project-id> --type data --status attached
strato quota list --level folder
```

`sandbox list` and `agent list` also accept `--org`. Use `--project` to narrow
`network list` to one project. These filters are opt-in, so an unfiltered
VM list still spans all organizations you can access.

### Edit a resource class

Inspect a site's resource classes before changing its burstable policy.
The CLI keeps settings you omit. For example, the following edit changes
only the CPU weight for future placement and growth.

```bash
strato resource-class list --site <site-id>
strato resource-class configure --site <site-id> --cpu-weight 250
```

Configuration requires a control plane with the conditional burstable policy endpoint.
If another operator edits the policy after the CLI reads it, the server returns HTTP 409.
List the classes again and review the current settings before retrying.

### Work with sandboxes

For a running sandbox, execute a script-grade command or open a fresh
interactive shell:

```bash
strato sandbox exec --env MODE=check --workdir /workspace <sandbox-id> -- make test
strato sandbox attach --shell /bin/bash <sandbox-id>
strato sandbox logs --follow <sandbox-id>
```

`exec` keeps stdout and stderr separate, forwards redirected stdin, and exits
with the command's status. `attach` requires a local terminal and starts a new
PTY shell; it does not reconnect to the sandbox's main process or an earlier
session. `logs` prints what the main process wrote.

Snapshots keep a sandbox's memory and disk as they are now:

```bash
strato sandbox snapshot create --name warm <sandbox-id>
strato sandbox snapshot list <sandbox-id>
strato sandbox snapshot delete <sandbox-id> <snapshot-id>
```

`fork` starts new sandboxes from a snapshot, for example one per attempt at a
task. Variables given with `--env` reach the commands run in the forks:

```bash
strato sandbox fork --count 4 --name attempt --env TASK=fix-login -o json <sandbox-id> <snapshot-id>
```

To open a server that runs in the sandbox, forward its port to your computer
and use `http://localhost:3000` there:

```bash
strato sandbox forward <sandbox-id> 3000
```

### Move files

`strato sandbox cp` copies a file or a directory into or out of a running
sandbox. A destination that ends in a slash gets the source's name:

```bash
strato sandbox cp ./my-project <sandbox-id>:/workspace     # its contents go into /workspace
strato sandbox cp ./run.sh <sandbox-id>:/workspace/        # makes /workspace/run.sh
strato sandbox cp -o json <sandbox-id>:/workspace/fix.patch .
```

It is one HTTP call underneath, so a script or an agent harness needs neither
the CLI nor a shell in the sandbox. Use an API key that may run commands in the
sandbox:

```bash
files=https://strato.example.com/api/sandboxes/<sandbox-id>/files

# Upload a directory, then a single file
tar -C ./my-project -cf - . | curl --fail -T - -H "Authorization: Bearer $STRATO_API_KEY" \
  -H "Content-Type: application/x-tar" "$files?path=/workspace"
curl --fail -T run.sh -H "Authorization: Bearer $STRATO_API_KEY" "$files?path=/workspace/run.sh&mode=0755"

# Download a file, then a directory
curl --fail --retry 10 -o fix.patch -H "Authorization: Bearer $STRATO_API_KEY" "$files?path=/workspace/fix.patch"
curl --fail -H "Authorization: Bearer $STRATO_API_KEY" "$files?path=/workspace/dist" | tar -xf - -C ./dist
```

The files belong to the user that the sandbox's image runs as, and that user's
permissions apply. A suspended sandbox is woken by the first request, which
answers `503` until the sandbox runs; `--retry` waits for it. Limits and errors
are described in [File transfer](/architecture/sandboxes#file-transfer).

Unpack what a sandbox sends into a new directory, because `tar` may follow links
that an earlier archive left there. `strato sandbox cp` takes care of that.

## Add a hypervisor

VMs run on agents — Linux hosts with KVM.

1. Go to **Agents → Add Agent** and name the host
2. Run the generated bootstrap command on the hypervisor host:

   ```bash
   curl -fsSL https://your-control-plane/api/agent-enrollments/install \
     | sudo bash -s -- 'enroll_v1_...'
   ```

That one command installs the agent and its host dependencies, attests the
host to SPIRE, and starts it under systemd. From then on the agent
authenticates with its automatically rotating SVID, so restarts reconnect on
their own. See [Deploying agents](/deployment/agents) for details, including
running the agent in Docker.

## Create your first VM

Before opening the form, check these prerequisites:

- Confirm the **project** in the header switcher. Organization onboarding
  creates a **Default Project**, which the UI selects when there is no saved
  selection. Switch to another project or create one if needed.
- In **Images**, import or upload an image and wait for **ready** status.
  Its architecture and hypervisor artifacts must match an online agent;
  see [images and storage](/architecture/storage).
- Confirm the agent is online, has sufficient capacity, and advertises the
  required backend. Installation of OVN chassis packages alone does not set
  up a site network; follow [agent networking](/deployment/agents) and the
  [networking architecture](/architecture/networking).
- Create a network in the selected project if it has none, then choose a
  project network for each VM interface. Projects do not receive an automatic
  network; reachability also depends on the host/site configuration.

Then:

1. Navigate to the VMs page and click **Create VM**.
2. Select the ready image and configure name, CPU, memory, disk, and network
   interfaces. Keep the default resource class for initial setup.
3. Optionally paste an SSH public key and **cloud-init user data**.
4. Click **Create** and wait for the UI to finish tracking convergence.
   Acceptance by the API does not yet mean the workload is ready.
5. Use **Start** if the VM is stopped and wait for running status. Open the
   serial console; a graphics console must be enabled at creation and needs
   a compatible guest image.

If an image is absent from the selector, check its ready status and project
visibility. If placement or boot fails, inspect the displayed error and agent
logs before retrying; use the [user guide](/guide/user-guide) for the next checks.

### Cloud-init user data

The optional user-data field is passed to the guest verbatim and runs at
first boot, so you can install packages, write files, create users, or run
arbitrary scripts. Any format cloud-init understands is accepted — a
`#cloud-config` document, a `#!` shell script, `#include` URL lists, a
`## template: jinja` template, or a complete MIME multipart document you
composed yourself:

```yaml
#cloud-config
packages:
  - nginx
write_files:
  - path: /etc/motd
    content: "provisioned by strato\n"
runcmd:
  - systemctl enable --now nginx
```

Your user data is combined with Strato's own provisioning (serial-console
setup, console password, the SSH key from the form); on conflicting
cloud-config keys your values win. Supplying a full MIME multipart document
instead replaces Strato's provisioning entirely — cloud-init then processes
exactly what you wrote, and console/SSH setup is up to you.

New x86_64 QEMU VMs read this configuration from the instance metadata service
by default. ARM64 QEMU and Firecracker VMs default to ISO. See
[Instance metadata and bootstrap](/guide/instance-metadata) for the
compatibility option and the replacement workflow for an existing VM.

## Viewing logs

```bash
# Docker Compose
docker compose logs -f control-plane

# Kubernetes
kubectl logs -f -l app.kubernetes.io/component=control-plane \
  -c strato-control-plane
kubectl get pods
```

See [Logging & Log Visibility](/deployment/logging) for VM console logs and
agent journal ingestion.

## Next steps

- [Graphics consoles](/guide/graphics-console) and
  [Windows guests](/guide/windows-guests)
- [Architecture Overview](/architecture/overview)
- [Deployment guides](/deployment/overview)
- [Local Development](/development/local-development)
