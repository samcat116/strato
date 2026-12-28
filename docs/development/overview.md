# Developer guide

Strato is a set of independent Swift packages and a Next.js frontend. This page
points you to the right guide and checks for the component you are changing.
To install and run Strato, see [Getting started](../guide/getting-started.md).

## Guides in this section

| Guide | Covers |
| --- | --- |
| [Local development](./local-development.md) | Prerequisites, building and testing each package, running the full stack |
| [Dagger CI](./dagger-ci.md) | The automatic checks, and how to run them locally |
| [End-to-end testing](./e2e-testing.md) | A real control plane, agent and VM on one Linux host |
| [Code review](./code-review.md) | What to check in a change, and the author's checklist |
| [Kubernetes troubleshooting](./troubleshooting-k8s.md) | Diagnosing a Helm deployment |

## Choose the component and checks

| Working on | Start here | Validation |
| --- | --- | --- |
| API, database, scheduler, IAM | [Control plane](../architecture/control-plane.md) | Control-plane package checks; tests require disposable PostgreSQL |
| Hypervisor, storage, networking, reconciliation | [Agent](../architecture/agent.md) | Agent package checks; real backend behavior requires Linux fixtures |
| Protocol or shared DTOs | [Wire protocol](../architecture/wire-protocol.md) | Shared package and affected consumers |
| Browser UI | [Frontend](../architecture/frontend.md) | Bun scripts in `control-plane/web/` |
| CLI | [CLI onboarding](../guide/getting-started.md#install-the-cli) | CLI package checks |
| Documentation | [Documentation map](../documentation.md) | `npm run docs:build` and `npm run docs:check` in `docs/` |

The generated Swift API client lives in `clients/swift/`, and
`vendor/SwiftFirecracker/` is a vendored package. Each package builds and tests
on its own. Use the [validation scope](./local-development.md#validation-scope)
to choose checks for your change, and report what actually ran. The automatic
checks compile the Swift production targets; they are not Swift test evidence.

## Read the contract before changing behavior

The [architecture overview](../architecture/overview.md) maps subsystem
boundaries. Preserve generation guards, agent-pulled desired
state, default-deny authorization, and the distinction between coordination and
session storage failures.

A documentation build, a mock agent, or a macOS package check cannot validate
KVM, libvirt, Firecracker, or OVN behavior. For that, follow
[End-to-end testing](./e2e-testing.md), and do not describe acceptance cases
you did not run as verified.

## Prepare a change for review

Follow the repository's `AGENTS.md`, preserve unrelated work, and read the
[code review guide](./code-review.md). Update the subsystem's documentation and
the generated API types in the same change, and describe validation coverage
and remaining blockers in the PR.

When you change documentation:

- Keep existing page URLs and anchors where possible.
- Add new pages to the sidebar in `docs/.vitepress/config.mts` and to the section overview page.
- Put proposals, audits and other planning material in `docs/internal/`, which is not published.
- Link to the canonical configuration guide instead of duplicating it.
- Label proposed, opt-in, and untested behavior explicitly.

`docs/agents/` and `docs/internal/` are repository-only and excluded from the
public site.
