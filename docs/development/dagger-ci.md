# Dagger CI

Dagger runs the checks every change needs: Swift compilation and formatting,
the agent protocol contract, the frontend, OpenAPI, and docs. The module is
`.dagger/modules/strato-ci/main.dang`. The checks run on a Dagger engine in the
maintainer's homelab for every push (see [Runs on every push](#runs-on-every-push))
and locally with Docker; no other workflow repeats them.
Use Dagger **1.0.1**. The module's `dang.toml` names the oldest API version that
works, so a newer engine is fine and an older one is not.
Nothing here needs a Dagger Cloud account.

## Run checks

Start Docker, then select the local engine from the repository root. This
explicit selection overrides any inherited remote engine setting:

```bash
export DAGGER_ENGINE=image://registry.dagger.io/engine:v1.0.1
dagger check -l                         # list available checks
dagger check                            # run every check
dagger check --check web-test            # frontend unit/component tests
dagger check --check web-browser         # Chromium tests with the mock API
dagger check --check control-plane-build # Linux compile check
dagger check -j 2                        # limit concurrent checks locally
dagger check -i                          # shell in a failed container
```

To see cache reuse, run the same command twice without changing its inputs:

```bash
time dagger check --progress plain
time dagger check --progress plain
```

The second run should show cached operations and complete much faster. This is
reuse of a previous result for identical inputs; it does not execute the test
body again. Changing a check's source, command, or dependencies invalidates the
affected operations. Images and external module references are pinned in
`dagger.lock`; commit that file with the configuration and module source.

## Change the module

`dagger.toml` installs the module and the Dang SDK. The SDK writes
`dagger-module.toml` and `dang.toml` beside `main.dang`; `dang.toml` records the
Dang language version and the Dagger API version. After editing the module or
changing either version, regenerate from the repository root and commit the
result:

```bash
dagger generate -y
```

The `WorkspaceSDK.generate.stale` check comes from the SDK and fails when those
files are out of date. Run `dagger lock update` to refresh the pinned images and
the SDK release.

## Coverage

| Check | Scope |
| --- | --- |
| `web-lint` | ESLint |
| `web-test` | Vitest unit/component tests |
| `web-build` | Next.js production build and TypeScript |
| `web-browser` | Chromium smoke tests with the checked-in mock backend |
| `agent-protocol` | Protobuf schema lint, breaking changes against the frozen v1 baseline and against `main`, generation drift, independent peers, and focused compatibility tests |
| `api-types` | Regenerate OpenAPI TypeScript and compare with checked-in output |
| `openapi` | Redocly OpenAPI lint |
| `agent-build`, `cli-build`, `client-build`, `control-plane-build` | Swift 6.4 Linux production compilation. The CLI check also runs the Python loopback integration suites. |
| `swift-format` | Strict formatting of every first-party source and test folder |
| `docs` | VitePress build and internal page links |
| `WorkspaceSDK.generate.stale` | Generated Dagger module files match `dagger generate` |

`agent-protocol` compares the schemas with the commit where the work branched
from `main`, using the public GitHub copy of `main` to find it. Comparing with
the tip of `main` would report fields added there later as deletions. Its
result stays cached until the schemas or their inputs change. The check needs full
Git history, so it fails in a shallow clone. A run on `main` itself
has nothing to compare beyond the frozen baseline.

Broad Swift suites remain opt-in; `agent-protocol` runs focused compatibility tests automatically:

```bash
dagger api call strato-ci swift-test --package shared stdout
dagger api call strato-ci swift-test --package agent stdout
dagger api call strato-ci swift-test --package cli stdout
```

The test environment adds Python and `scripts/tests/test-guest-daemon-bootstrap.py`
for the shared suite. The agent suite reads `agent/config.toml.example` from
the agent package.

Use the **Full Test Suite (manual)** GitHub workflow for the complete
Swift suite, including control-plane tests with disposable PostgreSQL.
The Dagger browser check does not exercise real passkeys, an actual control
plane, or guest VMs. Containers running on macOS are Linux checks; macOS package
resolution and native Apple Virtualization validation remain separate.

GitHub Actions handles releases, deployment, and the pull request checks
that need something Dagger does not have or that only matter for a few paths:
Helm, Rust guests, shell scripts, the Homebrew formula, the frontend image
build, and macOS package resolution. See the
[workflow reference](https://github.com/samcat116/strato/blob/main/.github/workflows/README.md).
Do not add a check to both.

## Runs on every push

`.github/workflows/dagger.yaml` runs `dagger check` on each push to a branch of
this repository, `main` and Dependabot's branches included. The result is the
**dagger check** status on the commit, so it shows on the pull request and on the
Trail. A newer push to the same branch cancels the run before it. The log ends
with the output of each failed check and the command that repeats it locally.

The job runs `webTest` and `webBrowser` first and then everything. Both have time
limits that they miss while four Swift builds use the same CPUs. One job runs at a
time, and others wait.

The job runs on `dagger-runners-strato`, a set of short-lived runners in the
maintainer's homelab. They connect to one long-lived Dagger engine on the same
machine, which keeps the caches described below. The runners, the engine and its
version are configured in the private homelab repository
(`nix/hosts/github-runner-2.nix` and `nix/modules/github-runner.nix`). To use a
newer Dagger API version in the module, update the engine there first.

A job has no Docker, and the engine refuses privileged containers. A job and
everything it runs in the engine reach the internet but not the home network.

The workflow must never run on `pull_request`: that would run a stranger's code
at home. A pull request from a fork therefore gets no Dagger run. Review it, then
push its branch here, or run `dagger check` locally, before merging it.

If the homelab is down, the job waits for up to a day and then fails. It starts by
itself when a runner is back. Until then, run `dagger check` locally.

Local execution downloads container images and package dependencies when needed;
it is not an offline build.

Dagger reads git metadata with go-git, which refuses a repository that sets
`extensions.worktreeConfig`. Dagger then logs `failed to open git repository`
and runs without branch or commit information. If no worktree uses a
`config.worktree` file, remove the setting with
`git config --unset extensions.worktreeConfig`.

## Check inputs and caches

Each check reads selected workspace paths; docs changes do not become Swift
build inputs, and frontend changes do not become backend build inputs.
Dependencies install before application source is copied so source changes can
reuse package installation; `web-browser` installs Chromium at that point too,
so a frontend edit does not download it again. Swift scratch caches use locked
mounts to prevent concurrent builds from writing the same tree.

Each Swift build check lists its own inputs: the package and the local packages
its manifest names with `.package(path:)`. The agent does not read the API
client and the control plane does not read `SwiftFirecracker`, so a change to
one does not rerun the other's build. When a manifest gains or loses a path
dependency, change that check's list in `main.dang` to match. The opt-in
`swift-test` call keeps the wider set because it serves several packages.

The build checks run `swift build --quiet`, which prints errors and warnings but
not one line per compile step, so a failure is easy to find in the log.

`agent-build` and `control-plane-build` also pass `-debug-info-format none`,
which cuts a clean build by about 40%. Nothing runs or ships the binaries these
checks produce. Test builds, release builds and the
cloud-session build cache (`scripts/ci/swift-build-cache.sh`) keep debug info: a test
crash needs line numbers, and the cache has to match the flags a plain
`swift build` uses in a session.

Workspace files reach the container with one fixed modification time, while
the `.build` cache volume keeps whatever the previous run built, often from
another branch. SwiftPM picks what to recompile by modification time, so on
its own it would skip a file whose content changed and link objects built from
the old source. That fails with undefined symbols when the edit adds a symbol,
and passes against stale code when it doesn't. Every Swift command that uses a
cached `.build` therefore runs through `scripts/ci/dagger-refresh-changed-inputs.sh`.
The script hashes the inputs, gives a fresh time to each file whose content
differs from the last successful run, and records the hashes in the cache volume
once the command succeeds. Builds, builds without debug info and the opt-in
`swift-test` call use separate volumes (`swift-6.4.4-<package>`,
`swift-6.4.4-nodebug-<package>` and `swift-6.4.4-test-<package>`), so each record
describes the objects stored beside it, and branches that build with different
flags do not rebuild each other's objects.

See the official [checking guide](https://docs.dagger.io/using/checking/).
