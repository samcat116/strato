# ADR 0011: Keep Swift test runs manual in PR CI

- **Status**: Accepted
- **Date**: 2026-12-15
- **Deciders**: Sam Schmitt
- **Scope**: STR-380, which Swift tests gate a pull request automatically
- **Affects**: PR Validation (`build.yaml`), Full Test Suite (`main-tests.yaml`), PR evidence
- **Updated**: 2026-12-23, the compile, protocol and frontend checks moved from PR Validation to Dagger. The decision is unchanged. 2027-01-01, the Dagger checks run on every push in the homelab instead of on Dagger Cloud for every trail.

## Context

PR Validation compiles the Swift packages without `--build-tests`. It neither
builds nor runs their test targets. The full Swift suite is the manually
dispatched **Full Test Suite (manual)** workflow. A behavior regression that
still compiles, or a test file that no longer compiles, can therefore pass
every automatic check. Generation semantics, wire DTOs, OpenAPI route drift
and response-contract tests protect a change only when someone runs them.

Two settings were measured for the control-plane PR job: compiling test
targets raised it from about 65s to 179s, and running the suite added about
342s. On 2026-12-15 the manual suite also showed that wall-clock bounds in the
agent's `SubprocessBudgetTests` fail on contended ARC runners. Running more of
the suite on every PR would bring that noise into PR checks.

Options considered:

1. Keep test runs manual and state the policy (chosen).
2. Also compile test targets on PRs. This catches a broken test target for
   about two minutes per control-plane run, but still runs nothing.
3. Also run a fast subset of invariant tests. This catches some behavior
   regressions automatically, but adds minutes, flake risk, and an ongoing
   choice of which tests belong in the subset.
4. Run the full suite on every PR.

## Decision

Swift test runs stay a human responsibility before merge. Automatic checks
promise compilation, plus the focused checks listed below, and nothing more.
The Swift compile checks are named `*-build`, so a green check is not read as
test evidence.

What runs automatically before merge. The first five are
[Dagger checks](../../development/dagger-ci.md), which run on every push:

| Check | Trigger | What it proves |
| --- | --- | --- |
| `agent-build`, `cli-build`, `client-build` | every push | Production targets compile on Linux |
| `control-plane-build` | every push | Production targets compile on Linux |
| `agent-protocol` | every push | `swift test` for the protocol peers and the shared `AgentProtocolCompatibilityTests` and `AgentProtobuf` suites |
| `web-test` | every push | Vitest unit and component tests |
| `web-browser` | every push | Playwright smoke tests against mocked APIs |
| Sandbox guest `test-init` | `sandbox-guest/**` changes | Rust fmt, tests and Clippy for the sandbox init and VM guest agent |
| Helm chart tests | `deploy/helm/**` changes | Lint, templates and security checks |

What does not run automatically:

- Swift test targets outside `agent-protocol`: not compiled, not run.
- Control-plane tests that need PostgreSQL.
- Real VM, guest, OVN or end-to-end validation. The mocked browser tests do not
  cover a real control plane or guests.

A skipped GitHub job reports as passing so that path filters stay safe for
required checks. A skipped or compile-only check is never evidence that tests ran.

## Consequences

- Before merging a change to Swift behavior, the author runs the affected
  suites locally or dispatches **Full Test Suite (manual)**:
  `gh workflow run main-tests.yaml --ref <branch>`.
- A PR description names the suites that actually ran, on which platform. It
  says so when it relies on the compile checks alone.
- The cost of the policy is that a broken test target or a compile-safe
  regression can merge green, and is found by the next manual run.
- Revisit this if such a regression reaches `main` and costs more than the
  runner time saved. The first dial is option 2 (`--build-tests` on the
  compile checks). Decide flaky wall-clock tests before option 3 or 4.
- This decision does not change branch protection, merge policy or deployment.
