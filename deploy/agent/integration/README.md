# Installer integration fixture

The path-scoped [Agent Installer Integration workflow](../../../.github/workflows/agent-installer-integration.yaml)
runs the checkout's actual `install.sh` in disposable Ubuntu 26.04/24.04 Linux
containers with real systemd and apt, against a new Compose control plane.
The script refuses to run outside an ephemeral GitHub-hosted Linux runner.
It uses a published immutable `main-<sha>` release for **both** control plane and
agent, selected from released artifacts (or explicitly via manual dispatch).
The installer downloads and verifies that agent's checksum. This tests the
current script against the named released pair, not unreleased Swift code.

The fixture checks:

- Ubuntu 24.04, non-root and missing download/checksum preflight refusals;
  the same one-time token must subsequently register successfully without a
  cached bootstrap from any failed attempt.
- Fresh user-mode networking installation through real companion services
  and SPIRE/mTLS, with a control-plane heartbeat at the selected version.
- Reinstallation preserving the registered agent ID and demonstrating a
  fresh heartbeat from the restarted service. An independently supervised
  Alloy running before the rerun must retain its files, state and process.
  The rerun leaves out `--network-mode user`, which the host must remember.
- An actual installer from the published `main-94118430026b` release (pinned
  by full commit and SHA256) sets up another host with the former Alloy unit
  and paths. The checkout's installer upgrades that host, preserves its
  registered identity, moves its legacy configuration/state, and starts
  the new service. This run leaves out `--network-mode user` too: the
  installer has to work it out from the host. Both use the same current
  published agent/control-plane pair: this proves installer state migration,
  not a binary/wire upgrade.
- A distinct Ubuntu 26.04 host has its own functioning Alloy before the
  first enrollment, and the current installer must preserve its separate
  process, executable, configuration, unit and state.

This deliberately uses user-mode rather than OVN networking: it does not
boot a VM, depend on KVM or test host Open vSwitch/FRR dataplane behavior.
Default OVN mode remains outstanding for #1967.
There is no production control plane, host, or persistent state in this
fixture. Do not run its privileged containers on a shared/self-hosted runner.
