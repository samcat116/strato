# Local Development

How to build, test and run Strato from a checkout. Strato is four Swift
packages (`control-plane/`, `agent/`, `shared/`, `cli/`), the generated API
client (`clients/swift/`), the vendored `vendor/SwiftFirecracker/` package, and
a Next.js frontend. Most package tests need no running services; control-plane
tests need PostgreSQL. The full stack runs on the same Docker Compose
deployment operators use.

## Prerequisites

- **Swift 6.4 or later** — all six Swift packages declare tools version 6.4.
  CI, remote setup, and Dockerfiles pin Swift 6.4.0. Linux release compilers
  must match the Swift runtime copied from the Docker build image.
- **Python 3** — for the guest-agent bootstrap fixtures in the shared and agent tests,
  and protocol validation generation
- **Bun** — for the frontend in `control-plane/web/` (not npm)
- **Docker** — only needed to run the full stack
- **cvc5** — optional locally, needed to run the IAM symbolic-analysis suites
  (see below)

Platform notes for running VMs:

- **Linux**: KVM (`/dev/kvm`), libvirt ≥ 11.5 (`libvirt-daemon-system`,
  `libvirt-clients` — the agent drives QEMU through libvirtd at
  `qemu:///system`, plus `swtpm`/`swtpm-tools` for TPM-backed guests),
  `qemu-utils`, `ceph-common` for Ceph-backed volumes, and for real networking
  `ovn-host` / `openvswitch-switch`
  (hypervisors run only the chassis side — see `deploy/ovn-central/`).
  The 11.5 floor covers local QEMU disks. Namespaced RBD attached through QEMU
  requires libvirt 11.6+; Firecracker/krbd-only Ceph clients do not require a
  reachable libvirt daemon.
- **macOS**: macOS 15+, a Mac with hardware virtualization available, and
  `brew install qemu` for `qemu-img`. The native `apple_virtualization` backend
  runs Linux guests matching the Mac's architecture. The executable must have
  the virtualization entitlement; see [macOS native agent](#macos-native-agent).

## Build and test

For the containerized checks that run automatically, see
[Dagger CI](./dagger-ci.md).

The Swift packages build and test separately. The agent, shared, and cli
suites need no running services. The control-plane suite needs a PostgreSQL
server reachable through the `DATABASE_*` environment variables (defaults: `localhost:5432`, user `strato`,
password `strato_password`, database `strato_test`). A disposable container
matching the defaults:

```bash
docker run -d --name strato-test-postgres \
  -e POSTGRES_DB=strato_test -e POSTGRES_USER=strato \
  -e POSTGRES_PASSWORD=strato_password \
  --tmpfs /var/lib/postgresql/data -p 5432:5432 postgres:15
```

The harness migrates a template database once per run and hands each test a
server-side clone, so the suite is safe to run in parallel worktrees against
the same server.

```bash
swift build --package-path control-plane
swift test  --package-path control-plane

swift build --package-path agent
swift test  --package-path agent

swift build --package-path cli
swift test  --package-path cli
bash cli/Tests/Integration/run.sh cli/.build/debug/strato

swift test  --package-path shared
```

While iterating, run a single suite:

```bash
swift test --package-path control-plane --filter <SuiteName>
```

### Validation scope

Choose checks for the behavior and consumers affected by the change. Focused
suites are sufficient for a localized fix when they cover the affected paths;
run complete affected package suites for broad changes, shared contracts,
dependencies, or test-harness changes. For documentation-only edits, check
links and the relevant documentation build rather than running Swift suites.
After checks pass, repeat or broaden them only for new changes, failures, or
unresolved risks. An explicit request for full validation still means full
validation.

[Dagger CI](./dagger-ci.md) compiles the Swift production targets, runs the
focused agent protocol compatibility tests, and checks the frontend, OpenAPI and
docs on every trail. Broad Swift package suites remain opt-in; the manual
`.github/workflows/main-tests.yaml` runs all of them. For the remaining GitHub
Actions checks, see `.github/workflows/README.md`. Report the actual package,
platform, and test scope; a build or a macOS run cannot prove Linux VM behavior.

To compare rootfs-cache verification under concurrent readers, run
`STRATO_CACHE_BENCHMARK=1 swift test --package-path agent --filter concurrentLookupBenchmark`.
It measures three passes of 16 concurrent lookups against a 64 MiB image on
the local filesystem. Timing is informational; compare runs on the same host
and toolchain. The benchmark is skipped in ordinary test runs.

Tests use [swift-testing](https://github.com/swiftlang/swift-testing)
(`@Test` / `#expect`), not XCTest. Keep control-plane tests in the template
clone harness and point `DATABASE_*` at a disposable test server.
Treat `ServeCommand did not shutdown before deinit` as the known Vapor teardown
race only after a clean rerun.

::: tip Cold builds are slow
A fresh checkout starts from an empty `.build` and can take 10+ minutes to
compile. Give builds a generous timeout rather than assuming they hung.
:::

### The IAM symbolic-analysis suites

The write-time guardrail report and conditioned-policy implication checks
(`docs/architecture/iam.md`) drive an SMT solver, and their suites skip
themselves when there is none. The rest of the suite is unaffected — the test
harness installs a permissive analyzer, so writing a binding in an unrelated
test needs no solver.

```bash
./scripts/ci/install-cvc5.sh ~/.local/bin
IAM_SYMCC_SOLVER_PATH=~/.local/bin/cvc5 swift test --package-path control-plane
```

The script downloads the pinned, checksum-verified cvc5 1.3.1 build for your
platform; `cvc5` anywhere on `PATH` works too. Without it those suites skip
themselves silently, so if you don't install it nothing covers them — CI won't
catch it for you automatically (see [validation scope](#validation-scope)).
The shipped control-plane image includes the solver.

## Frontend

The frontend uses Bun for all package and script work:

```bash
cd control-plane/web
bun install
bun run lint     # CI-enforced
bun run test     # CI-enforced unit and component tests
bun run test:e2e # CI-enforced browser smoke tests
bun run build    # CI-enforced
bun run dev      # dev server on http://localhost:3000
```

`bun run dev` serves the UI only; it needs a control plane to talk to. Bring
one up with the compose stack below.

### Device-bound browser sessions

Run `bun run test:device-session` in `control-plane/web` with Chrome 159,
Node.js and OpenSSL installed. The test creates two accounts. Use a disposable
control plane with its own PostgreSQL and Valkey stores, self-registration
enabled, and the following settings.

```bash
HTTP_TLS_ENABLED=true
WEBAUTHN_RELYING_PARTY_ID=strato.test
WEBAUTHN_RELYING_PARTY_ORIGIN=https://strato.test:58443
BASE_URL=https://strato.test:58443
```

Serve the control plane on `127.0.0.1:58083`. The test runs its own HTTPS
proxy on port 58443, pins a temporary certificate in isolated Chrome profiles,
and uses virtual passkeys and Chrome's software test keys. It shortens browser
cookie expiry to exercise repeated renewal, then checks an unsupported browser
by disabling DBSC in a second profile. Both profiles must sign out successfully.

## Formatting

Both are enforced in CI:

```bash
# Swift — .swift-format at the repo root (4-space indent, 120 columns)
swift format --in-place --recursive <changed dirs>
swift format lint --strict --recursive <dirs>

# Frontend
cd control-plane/web && bun run lint
```

## Running the full stack

There is no separate development compose file — use the single-host
deployment in `deploy/compose`, which is the same stack operators run:

```bash
cd deploy/compose
./setup.sh              # generates .env with strong random secrets
docker compose up -d
```

This starts PostgreSQL, Valkey, Loki, Prometheus, SPIRE, Envoy, the OpenBao key
service, the control plane, the frontend, and an nginx proxy.
Database migrations run automatically at control-plane startup — there is no
separate migrate step. Visit `http://localhost` and register; the first user
becomes the system administrator.

See the [Docker Compose deployment guide](/deployment/docker-compose) for
hostnames, TLS, and configuration.

### Running your own code

By default the stack pulls published images from GHCR
(`ghcr.io/samcat116/strato-control-plane:main`). To build from your working
tree instead, add `build:` settings in an untracked
`deploy/compose/docker-compose.override.yml`; do not edit the tracked compose
file:

```yaml
services:
  control-plane:
    build: {context: ../.., dockerfile: control-plane/Dockerfile}
    pull_policy: never
  frontend:
    build: {context: ../../control-plane/web, dockerfile: Dockerfile}
    pull_policy: never
```

Then run `docker compose up -d --build`. A cold control-plane image build
takes roughly 35 minutes.

::: warning Backing services are not reachable from the host
`deploy/compose` deliberately publishes only the proxy's port — PostgreSQL
and Valkey stay on the internal network. Running the control plane natively
(`swift run`) against them therefore requires publishing those ports
yourself in an override file.
:::

### Adding an agent

VMs need a hypervisor host. In the web UI go to **Agents → Add Agent**,
then run the generated bootstrap command on the host — it installs the
agent, attests it to SPIRE, and starts it. Enrollment needs the control
plane configured for SPIRE (`SPIRE_ENABLED=true` plus
`SPIRE_SERVER_API_ADDRESS`); `deploy/compose` sets this up for you.

To run an agent from source against a local control plane, copy
`agent/config.toml.example` to `./config.toml` and point `control_plane_url`
at your stack:

```bash
swift run --package-path agent StratoAgent --config-file ./config.toml
```

CLI arguments override config-file values. `control_plane_url` is required;
other common options are `log_level`, `network_mode` (`ovn` or `user`), and
`firecracker_binary_path`. See
[Deploying agents](/deployment/agents) for the full reference.

### macOS native agent

Build and ad-hoc sign the executable before running it:

```bash
swift build --package-path agent --product StratoAgent
codesign --force --sign - --entitlements deploy/agent/macos.entitlements \
  "$(swift build --package-path agent --show-bin-path)/StratoAgent"
```

Run that signed binary directly, rather than using a command that rebuilds it
and replaces the signature. Release tarballs apply the entitlement during
packaging. PR CI checks macOS dependency resolution; release CI also builds the
macOS ARM64 binaries.

Configure `network_mode = "user"` and `hypervisor_type = "apple_virtualization"`.
Authentication remains mandatory: configure `spiffe` with real file-based SVID
credentials and a trust bundle, or a usable Workload API source. There is no
macOS enrollment installer or launchd integration.

Create a VM with `hypervisorType: "apple_virtualization"` (or select Apple
Virtualization in the create dialog), a matching-architecture Linux disk image,
a local boot storage pool, and `metadataSource: "iso"`. The boot volume is
materialized as raw, including conversion from qcow2 source images. Leave
QEMU-only machine, graphics, guest-agent and optimized block options disabled.
Networking uses native NAT; OVN policies and inter-VM network guarantees are
unavailable. Instance metadata is disabled for Apple VMs; an explicit request to
enable it is rejected. The seed ISO provides hostname, SSH keys, and user data.
There is no serial socket or inbound SSH forwarding.

VMs cold-boot after the owning agent restarts. Managed volumes and EFI state
persist; RAM and device state do not. Checkpoints and sandbox execution are
unsupported on this backend. See the [driver contract](../architecture/agent.md#native-macos-driver).

Apple Virtualization agents report the framework's minimum and maximum guest
memory in their hypervisor registration. Guest memory must be a multiple of
1 MiB. Register a compatible Mac before creating or resizing an Apple VM;
registrations without memory bounds must be refreshed. The API checks these
bounds before saving desired state, placement checks the selected host, and
the agent validates its current bounds before creating VM files.

The opt-in `AppleVirtualizationRuntimeTests.nativeLifecycle` test starts a
small disposable EFI VM, pauses, resumes and stops it. It requires an entitled
test host as well as available hardware virtualization. Ordinary package tests
skip this hardware check and exercise configuration and recovery contracts.

## Kubernetes

To develop against the Helm chart, install it into a local cluster:

```bash
minikube start --memory=4096 --cpus=2
cd deploy/helm/strato-control-plane
helm dependency build
helm install strato . \
  --set image.repository=ghcr.io/samcat116/strato-control-plane \
  --set frontend.image.repository=ghcr.io/samcat116/strato-frontend \
  --set image.tag=main --set frontend.image.tag=main
kubectl port-forward service/strato-strato-control-plane-frontend 8080:3000
```

Visit `http://localhost:8080` for the UI; forwarding the control-plane service
provides the API only. The chart defaults to local image names, so select
published images as above or load your own builds into the cluster.

Iterating means rebuilding images and running `helm upgrade`. See the
[Kubernetes deployment guide](/deployment/kubernetes) and
[Kubernetes troubleshooting](/development/troubleshooting-k8s).

## Documentation site

The docs are a [VitePress](https://vitepress.dev) site:

```bash
cd docs
npm ci
npm run docs:dev
npm run docs:build
```

VitePress checks page links during the build. Also check fragment targets and
links in repository-only Markdown; the site build cannot verify external
services or prove that deployment examples work on real infrastructure.
`docs/agents/` and `docs/internal/` are excluded from the site.
See the [documentation map](../documentation.md) for public entry points.

## Next steps

- [End-to-end testing](./e2e-testing.md)
- [Code review](./code-review.md)
- [Architecture overview](/architecture/overview)
- [Deployment overview](/deployment/overview)
