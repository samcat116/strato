# Getting Started

This guide installs Strato, signs you in, enrolls a hypervisor, and boots a
first VM. Both install paths generate their own secrets. The commands are an
initial setup: for production TLS, durable storage, and upgrades, follow the
[deployment guides](../deployment/overview.md). To work on Strato itself, see
[local development](../development/local-development.md).

## Choose a path

| | Best for | Details |
|---|---|---|
| **Docker Compose** | A single host, trying Strato out | [Docker Compose guide](../deployment/docker-compose.md) |
| **Kubernetes (Helm)** | Clusters, HA control plane | [Kubernetes guide](../deployment/kubernetes.md) |

## Prerequisites

### Control plane

- **Docker Compose** — Docker Engine with the Compose plugin, on a single host
- **Kubernetes (Helm)** — a cluster (minikube, kind, or managed) and Helm v3+

### Hypervisor hosts (agents)

VMs and sandboxes run on agents: Linux hosts with KVM. An agent can share a
machine with the control plane or run on separate hosts. Each host needs:

- The KVM kernel module (`/dev/kvm` access).
- Outbound connectivity to the control plane. Agents dial out; the hypervisor
  needs no inbound ports.
- libvirt 11.5 or later for QEMU VMs, and 11.6 or later for QEMU VMs on Ceph
  RBD volumes.

The [enrollment install script](#add-a-hypervisor) installs the rest: QEMU,
libvirt, the Ceph RBD client tools, the OVN/OVS chassis packages, and swtpm and
OVMF for Secure Boot and TPM guests. Hypervisors run only the OVN chassis side;
the per-site OVN central services run separately (see `deploy/ovn-central/`).

::: info macOS
A Mac can build and run the control plane, CLI, and web UI. The agent's
Apple Virtualization backend runs same-architecture Linux VMs for development
only, without OVN networking or sandboxes; see
[macOS native agent](../development/local-development.md#macos-native-agent).
:::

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
[Docker Compose guide](../deployment/docker-compose.md).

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

Visit `http://localhost:8080`. Use this exact hostname and port: it is the
chart's default WebAuthn origin.

- The chart defaults to local image names; the overrides select the published
  images. Pin matching immutable tags for reproducible deployments.
- Credentials are generated into the `strato-strato-credentials` secret and
  reused across upgrades.
- The port-forward gives browser access only. External agents need the mTLS
  and SPIRE routes described in the
  [Kubernetes guide](../deployment/kubernetes.md), which also covers Gateway
  exposure, TLS, and the WebAuthn hostname.

## First login

1. On the sign-in page, click **Create the first one**, enter a username,
   email, and display name, and click **Continue**.
2. Click **Create Passkey** and follow your browser's prompts (Touch ID, a
   security key, and so on).
3. Complete onboarding to create your organization. It gets a first project
   named **Default Project**.

::: warning The first account is the system administrator
Register yourself before exposing the URL to others. To create the rest of
your users by invitation, turn off
[self-registration](../deployment/overview.md#self-registration).
:::

## Install the CLI

`strato` is a single binary that drives the same API as the UI. It is
optional: everything in this guide can also be done in the browser.

### Homebrew (recommended on macOS)

```bash
brew install stratocloud/strato/strato
```

The formula installs the released binary, and `brew upgrade` picks up each
stable release. macOS builds are Apple Silicon only. The tap also works under
Homebrew on Linux (x86_64 and arm64); those binaries link the host's glibc and
are built on current Ubuntu, so older distributions cannot run them.

### Direct download

Every release publishes a CLI-only tarball per platform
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

On Linux, use `sha256sum -c` instead of `shasum -a 256 -c`.

### Sign in

```bash
strato login --server https://strato.example.com
strato vm list
```

`login` opens your browser to approve the sign-in and stores the token per
context; `strato context use` switches between control planes.

See [CLI workflows](./cli.md) for VM and sandbox setup, diagnostics and administration,
and [storage from the CLI](./cli-storage.md) for images, volumes and snapshots.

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

### Work with a sandbox

Run a command in a running sandbox, open an interactive shell, or read what its
main process wrote:

```bash
strato sandbox exec --env MODE=check --workdir /workspace <sandbox-id> -- make test
strato sandbox attach --shell /bin/bash <sandbox-id>
strato sandbox logs --follow <sandbox-id>
```

`exec` keeps stdout and stderr separate, forwards redirected stdin, and exits
with the command's status. `attach` requires a local terminal and starts a new
PTY shell; it does not reconnect to the sandbox's main process or an earlier
session.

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
are described in [File transfer](../architecture/sandboxes.md#file-transfer).

Unpack what a sandbox sends into a new directory, because `tar` may follow links
that an earlier archive left there. `strato sandbox cp` takes care of that.

## Add a hypervisor

1. Go to **Agents → Add Agent** and name the host.
2. Run the generated bootstrap command on the hypervisor host:

   ```bash
   curl -fsSL https://your-control-plane/api/agent-enrollments/install \
     | sudo bash -s -- 'enroll_v1_...'
   ```

The command installs the agent and its host dependencies, attests the host to
SPIRE, and starts `strato-agent.service`. The agent then authenticates with an
automatically rotating SVID, so restarts reconnect on their own. See
[Deploying agents](../deployment/agents.md) for host requirements and
configuration details.

## Create your first VM

Check these first:

- **Project.** Confirm the project in the header switcher. A new organization
  has one, **Default Project**.
- **Image.** In **Images**, import or upload an image and wait for **ready**
  status. Its architecture and hypervisor artifacts must match an online
  agent; see [images and storage](../architecture/storage.md).
- **Agent.** Confirm the agent is online, has capacity, and advertises the
  required hypervisor. Installing the OVN chassis packages does not set up a
  site network; follow [Deploying agents](../deployment/agents.md) and the
  [networking architecture](../architecture/networking.md).
- **Network.** Create a network in the project if it has none. Projects get no
  automatic network, and reachability also depends on the site configuration. A
  new network has IPv6. Add an IPv4 subnet if the site has no IPv6 uplink, or if
  the VM needs destinations that have only IPv4, such as GitHub.

Then:

1. On the **VMs** page, click **Create VM**.
2. Select the ready image and set the name, CPU, memory, disk, and network
   interfaces. Keep the default resource class.
3. Optionally add an SSH public key, and
   [cloud-init user data](#cloud-init-user-data) on the **Guest Setup** tab.
4. Click **Create VM** and wait for the UI to report convergence. The API
   accepting the request does not mean the guest has booted.
5. Start the VM if it is stopped, wait for running status, and open its
   **Console** tab. The **Display** tab needs a
   [graphics console](./graphics-console.md), which is chosen at creation.

If an image is missing from the selector, check its status and project
visibility. If placement or boot fails, read the displayed error and the
[logs](#viewing-logs) before retrying.

### Cloud-init user data

User data is passed to the guest verbatim and runs at first boot. Any format
cloud-init understands is accepted: a `#cloud-config` document, a `#!` shell
script, an `#include` URL list, a `## template: jinja` template, or a complete
MIME multipart document.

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
setup, console password, the SSH key from the form). On conflicting
cloud-config keys your values win. A full MIME multipart document replaces
Strato's provisioning entirely, so console and SSH setup are then up to you.

x86_64 QEMU VMs read this configuration from the instance metadata service by
default; other VMs read it from a seed ISO. See
[Instance metadata and VM bootstrap](./instance-metadata.md).

## Viewing logs

```bash
# Docker Compose
docker compose logs -f control-plane

# Kubernetes
kubectl logs -f -l app.kubernetes.io/component=control-plane \
  -c strato-control-plane
kubectl get pods
```

See [Logging](../deployment/logging.md) for VM console logs and agent journal
ingestion.

## Next steps

- [User guide](./user-guide.md)
- [Graphics consoles](./graphics-console.md), [CPU types](./cpu-types.md), and
  [Windows guests](./windows-guests.md)
- [Architecture overview](../architecture/overview.md)
- [Deployment guides](../deployment/overview.md)
