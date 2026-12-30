# ADR 0023: Host software has one catalog and explicit ownership

- **Status**: Accepted (`strato-agent host setup` implements managed mode since #1965, and agent updates start its automatic steps since #2134; the installer handover, #1975, is subsequent work)
- **Date**: 2026-12-28
- **Scope**: #1960, host software requirements and configuration ownership
- **Affects**: agent, host installer, host setup, dependency observation

## Context

The bootstrap shell, the agent's preflight and recurring dependency probes
have separately maintained names, pins, version floors, checksum rules and
service settings. A missed update can leave a previously working host claiming
capabilities it cannot provide. The installer also operates on machines that
may already have libvirt, FRR, OVN, identity or telemetry configured by other
software. Installing a newer copy or restarting the wrong service is not a
safe reconciliation strategy.

## Decision

**The agent carries the host software catalog.** It names package sets by
architecture and required installation option, prerequisites, managed release
pins and the provenance of their checksums, version floors and known problems,
configuration and supervisor locations, ownership and functional checks. The
read-only `strato-agent host-software` command prints versioned JSON without
reading the host's configuration or inspecting live services. Other tools may
read it before they have enrolled the host. The catalog is a contract, not
proof that anything is installed, working or authorized for modification.

Version checks consume the catalog, including the distinct libvirt minimum for
ordinary QEMU placement and namespaced RBD attachment. Cross-plane snapshot
compatibility still shares its Firecracker feature version in `StratoShared`;
the catalog references that invariant. Known problems remain warnings or
placement gates as they were before, rather than every newer version becoming
a mandatory upgrade. A Debian/Ubuntu package is not pinned to a fabricated
release or checksum: its signed package repository supplies an eligible
candidate; the agent checks what actually runs and whether it works. Pinned
upstream assets carry the version and architecture-specific verification
mechanism. When upstream publishes a checksum manifest, the manifest is named
as such, not represented as a reviewed in-tree digest. The catalog's own version
of every program has a reviewed digest for the exact asset, because Strato
installs those by itself during agent updates (#2134). A version that an operator
chose instead uses the published manifest, and needs an operator to install it. Missing or unrecognized checksums must fail closed in future
managed setup; choosing a different pin is not permission to run an unverified
binary. Agent-release archive patterns identify the publishing release kind
(version tag or agent-only main prerelease), the matching architectures and
the adjacent checksum filename. Sandbox guest archives are version-tagged
release assets only; this static contract does not prove an upload completed.
Configuration paths are absolute known host locations; agent configuration
keys that select external paths are listed separately. This foundation does
not change the bootstrap's existing behavior.

**Managed and external are distinct modes.** Managed setup may install and
reconcile Strato-owned software and explicitly selected host configuration,
after proving ownership and checking its effects. It does not continuously
update or restart a shared service just because its catalog pin or package
candidate changed. External mode installs no packages, writes no host
configuration, changes no units or supervision, and performs no upgrade or
repair of external services; it observes the same requirements and reports
missing or incompatible dependencies. It is suitable for declaratively
managed hosts (NixOS, Ansible) and externally supervised agents. Mode is an
operator decision, not inferred from a version mismatch. This ADR establishes
the contract for subsequent host setup work; it does not implement that mode
switch in this change.

**Shared services retain their owner.** If a suitably configured existing
libvirt, OVS/OVN, FRR, Ceph or identity service fits, use it without replacing
it. If it does not fit, report what is needed and ask the operator to resolve
it or explicitly select an ownership/configuration plan. A Strato-owned
companion (such as `strato-alloy.service`) has distinct paths and unit names;
legacy paths alone do not prove ownership. Do not adopt, overwrite, disable,
or restart someone's service merely because a name, binary, port or version
matches. Separate functional readiness from whether software is present;
running-version observations and package changes must never withdraw working
instances or trigger spontaneous host mutations. For upgrades that may affect
workloads or stored snapshots, verify compatibility and choose a maintenance
window and rollback before any change.

## Consequences

- Agent checks and the printable catalog agree on minimums and known problems;
  test fixtures compare the shell's bootstrap pins, hashes and package list
  against the catalog until the bootstrap handover is implemented.
- No new package installation, service operation, or host configuration action
  occurs merely from printing the catalog. The existing Linux installer still
  uses its checked bootstrap mirror; it will consume the catalog as part of
  the managed host setup and installer handoff (#1965, #1975). The new CLI works
  on development macOS builds without promising that Linux software can run on
  macOS. Capability probes remain authoritative for the actual host.
- Firecracker has an external installation contract for now, not a new
  automatic pin; that requires real KVM snapshot compatibility testing (#1976).
- The catalog describes current settings and check entry points, not an
  executable recipe. Each managed writer needs an explicit ownership and
  compatibility check before it acts.

## Alternatives considered

- Copy another list into install.sh or the docs: adds a third place to drift.
- Download current upstream requirements dynamically during setup: changes an
  installed binary's meaning over time, makes offline use impossible and
  introduces unreviewed code and metadata into privileged setup.
- Treat all host services as Strato-managed: risks overwriting an existing
  service or interrupting workloads on a shared host.
