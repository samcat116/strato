# GitHub Actions Workflows

GitHub Actions handles what [Dagger](../../docs/development/dagger-ci.md) does
not: path-specific pull request checks, main-branch and release builds, and the
manual full test suite. The Dagger checks run on the self-hosted
`dagger-runners-strato` ARC scale set and the test suite on
`swift-runners-strato`; everything else runs on GitHub-hosted runners. PR and
main-branch workflows cancel superseded runs through `concurrency` groups.

| Workflow | File | Trigger |
| --- | --- | --- |
| Dagger Checks | `dagger.yaml` | Pushes to every branch; manual |
| PR Validation | `build.yaml` | Pull requests |
| Helm Chart Tests | `helm-test.yml` | Pull requests and pushes to `main` that touch the chart or the files it shares with Compose; manual |
| Build Sandbox Guest Image | `sandbox-guest.yaml` | Pull requests touching `sandbox-guest/**`; `v*` tags; manual |
| Full Test Suite (manual) | `main-tests.yaml` | Manual only |
| Main Branch Build | `main-build.yaml` | Pushes to `main` |
| Release | `release.yaml` | `v*` tags |
| Probe Agent Artifacts | `agent-artifact-probes.yaml` | Called by `main-build.yaml` and `main-tests.yaml` |
| Swift Build Cache | `swift-build-cache.yaml` | Daily; manual |
| Deploy VitePress Docs | `deploy-docs.yml` | Pushes to `main` touching `docs/**`; manual |
| Claude Code | `claude.yml` | `@claude` mentions in issues and PRs |

## No broad Swift tests run automatically

CI runs no broad `swift test` on a push or a pull request. Dagger's `*-build`
checks compile each package without `--build-tests`, so test targets are not
even type-checked: a green check means "compiles", not "tested". The one
exception is Dagger's `agent-protocol` check, which runs the protocol peer
tests and the shared `AgentProtocolCompatibilityTests`/`AgentProtobuf` suites.
[ADR 0011](../../docs/internal/adr/0011-keep-swift-tests-manual-in-pr-ci.md)
records the decision, what each automatic check covers, and when to revisit it.

Consequences:

- Running the suites before merging is the author's responsibility. See
  [local development](../../docs/development/local-development.md#validation-scope).
  Say in the PR which suites ran, or that it relies on the compile checks alone.
- A test file that stops compiling will merge green. Building with
  `--build-tests` without running the suite would close that gap at a fraction
  of the test run's cost.
- `Full Test Suite (manual)` runs everything on demand: dispatch it from the
  Actions tab or with `gh workflow run main-tests.yaml --ref <branch>`.

Two non-Swift test gates run on PRs: the Helm chart jobs (`helm-test.yml`) and
the Rust `cargo fmt`/`test`/`clippy` gate for the sandbox init and VM guest
daemons (`sandbox-guest.yaml`).

## Workflows

### Dagger Checks (`dagger.yaml`)

Dagger runs the checks every change needs: Swift compilation and formatting, the
agent protocol contract, frontend lint, tests and build, OpenAPI, and docs. They
live in `.dagger/modules/strato-ci/`, and this workflow only starts them on the
`dagger-runners-strato` runners. `dagger check` runs the same ones locally with
Docker. See [Dagger CI](../../docs/development/dagger-ci.md). The workflows below
do not repeat them; do not add a check to both.

It runs on `push`, never on `pull_request`. See [Runners](#runners).

### PR Validation (`build.yaml`)

A `changes` job (`dorny/paths-filter`) detects what changed and gates each job
with `if:`, so most PRs run none of them. A job skipped this way still reports
as passing, so every job is safe to use as a required status check.

- **Shell Scripts** (`deploy/agent/**`, `deploy/compose/**/*.sh` and the Compose
  files they exercise): `bash -n`, shellcheck, and the `deploy/*/tests/*-test.sh`
  suites, including a real handshake with the Compose Envoy configuration.
- **Homebrew Formula Template**: renders the formula template.
- **Homebrew Formula Install** (`macos-latest`): installs the formula for the
  last stable release that has every CLI file.
- **Package.resolved macOS Drift Check** (`macos-15`, compiles nothing): the
  agent manifest gates Linux-only products with `.when(platforms:)`, so
  resolving on macOS must produce the same pins. Linux cannot catch a
  regression here.
- **Docker Build Check (Frontend)**: builds the frontend image when
  `control-plane/web/Dockerfile`, the web package manifest or its lockfile
  change.

> [!WARNING]
> No push or pull request workflow builds the Swift Dockerfiles from source.

Both Swift Dockerfiles branch on the `PREBUILT_ARTIFACTS` build argument: unset,
they compile Swift in the image; set, they copy a prebuilt binary.
`main-build.yaml` and `release.yaml` always set it. A break in the in-image
`swift build -c release`, either apt-dependency block, or the `--show-bin-path`
copy therefore surfaces only in the opt-in `docker_source_build` input of
`main-tests.yaml`. The source path is live (the Compose guide documents running
from source), so tick that input after touching either Dockerfile.

### Helm Chart Tests (`helm-test.yml`)

Three jobs on `ubuntu-latest`: Helm linting, template validation against the
chart's `ci/*-values.yaml` files, and security scanning.

### Build Sandbox Guest Image (`sandbox-guest.yaml`)

- `test-init` runs on every trigger: `cargo fmt --check`, `cargo test`, and
  `cargo clippy` for the shared Cargo package, cross-checked for musl.
- `build` (skipped on pull requests) builds the sandbox guest base image and the
  VM daemon packages for x86_64 and aarch64.
- On a tag, the publish jobs upload the tarballs, checksums and manifests to the
  release. They need `test-init` and every `build` leg, so a failed or missing
  validation publishes nothing.
  `.github/scripts/check-sandbox-guest-publication-gate.py` enforces that gate
  on every PR that touches the workflow. A manual run keeps the tarballs as CI
  artifacts instead.

### Full Test Suite (`main-tests.yaml`)

Manual only, so it costs nothing until someone starts it. Inputs:

| Input | Default | Effect |
| --- | --- | --- |
| `validation_scope` | `full` | `full` runs the Swift suites. `agent-artifacts` skips them and instead runs the main static-agent build, both bare-host probes and manifest assembly, without publishing; the archives, checksums and manifest are kept as Actions artifacts |
| `docker_source_build` | `false` | Also builds the control-plane and agent images from source. Adds about 40–60 minutes |

The full scope runs two jobs on the ARC scale set. `Test Swift Packages` covers
shared, agent, CLI, API client and SwiftFirecracker. `Test Control Plane` runs
against a throwaway Postgres 15 container. They claim
separate scratch-slot pools (`packages-tests`, `control-plane-tests`) because
they build disjoint component sets.

### Main Branch Build (`main-build.yaml`)

Runs on every push to `main`, without tests:

- Swift release binaries for x64 and arm64.
- Multi-arch control-plane, agent and frontend images, pushed to GHCR.
- A commit-specific agent prerelease, published after both Linux architecture
  probes (`agent-artifact-probes.yaml`) and image publication succeed. See
  [agent updates](../../docs/architecture/agent-updates.md#main-branch-bare-host-artifacts).

### Release (`release.yaml`)

Runs when a `v*` tag is pushed:

- Creates the GitHub release with a changelog.
- Builds and pushes multi-arch Docker images to GHCR.
- Builds Swift binary tarballs for Linux (x86_64, arm64) and macOS (arm64) and
  uploads them with the agent manifest and source assets.
- Bumps the Homebrew formula for a non-prerelease tag.

The VM guest agent tarballs and their checksum manifests come from
`sandbox-guest.yaml` on the same tag.

### Swift Build Cache (`swift-build-cache.yaml`)

Daily and on demand, on `main` only. Builds the agent and control plane with
their test targets on a GitHub-hosted runner and replaces the assets of the
`swift-build-cache` prerelease. Claude cloud sessions restore them with
`scripts/ci/swift-build-cache.sh` to skip the cold build. It is not a check, and
nothing depends on it.

### Docs Deployment (`deploy-docs.yml`)

Builds the VitePress site (`npm run docs:build` in `docs/`) and deploys it to
GitHub Pages.

### Claude Code (`claude.yml`)

Starts the Claude Code assistant when `@claude` is mentioned in an issue, a PR
comment or a review.

## Dependency updates

Dependabot is configured in [`.github/dependabot.yaml`](../dependabot.yaml).

- **Swift**: weekly version updates for all six packages. `swift-protobuf` is
  ignored because the runtime must be bumped together with the pinned
  generator and the generated output. Dependabot's hosted updater chooses its
  own Swift toolchain; nothing here pins it, and PR CI does not verify it. If
  the updater fails, check the toolchain in its log against the packages'
  tools version.
- **JavaScript**: the web app in `control-plane/web` uses the `bun` ecosystem and
  the docs project in `docs/` uses `npm`. Both set
  `open-pull-requests-limit: 0`, which disables routine version PRs but not
  security PRs. Keep Dependabot security updates enabled in the repository
  settings.

## Runners

This repository is public, and both self-hosted sets are in a home network. No
`pull_request` workflow may use them, because it would run code from forks there. A
fork's pull request can still change a workflow to name one of them, and GitHub runs
the changed file. Only the approval of such runs stops that: under **Settings >
Actions > General**, keep the approval for fork pull requests on **Require approval
for all external contributors**, and read a pull request's workflow changes before
approving its run.

### ARC scale set: `dagger-runners-strato` (x64)

Used by the Dagger checks only. A job has no Docker and no caches of its own. It
gets the `dagger` program and a `DAGGER_ENGINE` that points at the engine beside it,
where the work happens. See
[Dagger CI](../../docs/development/dagger-ci.md#runs-on-every-push).

### ARC scale set: `swift-runners-strato` (x64)

Used by:

- The manual full test suite (`main-tests.yaml`).
- Main-branch x64 Swift release binaries (`main-build.yaml`).
- Release x64 Swift image binaries (`release.yaml`): the jemalloc-linked
  binaries that the container images copy in.

A job gets a privileged Docker container, so it can take over the runner host.

Jobs target the scale set with `runs-on: swift-runners-strato`. ARC scale-set
runners match on exactly one label, the installation name, so never combine it
with `self-hosted`, `Linux`, or architecture labels.

Swift jobs run directly on the runner pod, not in a job container, so the
runner image must provide the pinned Swift toolchain. vapor/swiftly-action is
not used on these runners because it breaks on ARC pods, where `$USER` is unset.
The runner image is managed in the homelab repository, not here. Both scale sets
are defined there in `nix/hosts/github-runner-2.nix`.

Requirements for the runner image and pods:

- The Swift toolchain matching the `swift:x.y.z-noble` tag the Dockerfiles build
  with, with `swift` on `PATH`. The shared build setup
  (`.github/actions/swift-build-env`) verifies the version before claiming a
  scratch slot.
- `git`. SwiftPM needs it, and without it `actions/checkout` falls back to a
  REST tarball download.
- Docker available to jobs (dind mode). The control-plane test job starts
  Postgres with plain `docker run`, published to the pod on `127.0.0.1:5432`.
- A persistent hostPath pool of build-scratch slots, surfaced to jobs as
  `RUNNER_BUILD_SCRATCH_ROOT` / `RUNNER_BUILD_SCRATCH_SLOTS`.
  `.github/scripts/claim-build-scratch.sh` flocks one slot per job and exports it
  as `--scratch-path`. Without the pool the script falls back to a pod-local
  directory and the job builds cold. A job wipes only its own slot, and only
  past about 10 GB. Slots are always safe to delete by hand.
- Optionally, a `/cache/swiftpm` hostPath for the shared SwiftPM cache. Jobs fall
  back to a pod-local directory when it is absent.

### GitHub-hosted runners

| Runner | Used for |
| --- | --- |
| `ubuntu-latest` | PR validation, Helm tests, sandbox guest tests and x86_64 build, docs deployment, Claude Code, the opt-in Docker source build, x64 image assembly from prebuilt binaries, release housekeeping |
| `ubuntu-24.04` | Main-branch and release x86_64 Swift binaries for the images, release x86_64 binary tarball, the Swift build cache, x64 agent artifact builds and probes |
| `ubuntu-24.04-arm` | Main-branch and release arm64 Swift binaries and images, arm64 tarballs, probes and sandbox guest builds |
| `macos-latest` | Homebrew formula install check and formula bump |
| `macos-15` | `Package.resolved` drift check |
| `macos-26` | Release macOS binaries; its default Xcode has the macOS 26 SDK that swift-certificates needs |

Hosted Linux release and agent-artifact builds run inside the pinned
`swift:6.4.4-noble` container, so the compiler never depends on the runner image
and the binaries link against the runtime the Dockerfiles ship. The Swift build
cache instead installs the toolchain that cloud sessions use, through
`.claude/hooks/startup.sh`.

### Bumping the Swift toolchain

Change these together:

1. The Dockerfiles.
2. The `swift:x.y.z-noble` container tags in `main-build.yaml`, `main-tests.yaml`
   and `release.yaml`.
3. The version and install scripts in `.github/scripts/`.
4. The image and the `swift-x.y.z-` cache volume names in
   `.dagger/modules/strato-ci/main.dang`, and the image digest in `dagger.lock`.
5. `SWIFT_VERSION` in `.claude/hooks/startup.sh`, which cloud sessions and the
   Swift build cache use.
6. The ARC runner image, in the homelab repository. Give the scratch mount a new
   toolchain-specific root (for example `/cache/build-scratch/6.4.4-noble-r1`)
   so the old compiler's cache is not reused.

## Troubleshooting

**A Swift job does not start.** Check that the scale set is online in the
repository settings, that `runs-on` is exactly `swift-runners-strato`, and that
the listener and runner pods are up: `kubectl get pods -n <arc-namespace>`.

**A Swift job fails with missing symbols your diff cannot explain.** Suspect a
stale build cache in the scratch-slot pool. Rerun the job; delete the slot if it
repeats.

**A job cannot reach Docker.** Check the runner pod's dind sidecar and the
runner user's access to the Docker socket.
