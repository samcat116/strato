# Documentation map

Every published page, by what you are trying to do. These pages follow the
repository's `main` branch; a released image or an installed deployment can be
older.

| Goal | Start here |
| --- | --- |
| Understand the platform | [What is Strato?](./guide/what-is-strato.md) |
| Install it and boot a first VM | [Getting started](./guide/getting-started.md) |
| Use an existing installation | [User guide](./guide/user-guide.md) |
| Configure and operate it | [Deployment and operations](./deployment/overview.md) |
| Integrate with the API | [API reference](./api-reference.md) |
| Understand how a subsystem works | [Architecture overview](./architecture/overview.md) |
| Change the code | [Developer guide](./development/overview.md) |

## Users

- [User guide](./guide/user-guide.md): projects, images, networks and workload access
- [Instance metadata](./guide/instance-metadata.md), [graphics console](./guide/graphics-console.md),
  [CPU types](./guide/cpu-types.md) and [Windows guests](./guide/windows-guests.md)
- [CLI installation and login](./guide/getting-started.md#install-the-cli)

## Operators {#operator-tasks}

The [deployment overview](./deployment/overview.md) lists every operator page
with its scope: installation with Compose or Helm, agents, Ceph, networking,
identity, health, logging and observability.

## Developers

- [Local development](./development/local-development.md),
  [end-to-end testing](./development/e2e-testing.md) and [Dagger CI](./development/dagger-ci.md)
- [Code review](./development/code-review.md)
- [Kubernetes troubleshooting](./development/troubleshooting-k8s.md) and
  [WebAuthn debugging](./debugging/webauthn.md)
- [Architecture page index](./architecture/overview.md#document-index)

## Opt-in and unvalidated features

Each page states its own status at the top. The features that are off by
default or not yet proven on real hosts:

- [Host memory density profile](./deployment/host-memory-profile.md): opt-in per host.
- [Automatic idle suspension of sandboxes](./architecture/sandbox-suspension.md):
  off by default and not validated on real VMs.
- [Guest identity](./deployment/guest-identity.md): live migration of a guest
  with certificates, and ARM64 hosts, are not validated end to end.
