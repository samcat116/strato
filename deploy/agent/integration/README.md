# Installer integration fixture

The path-scoped [Agent Installer Integration workflow](../../../.github/workflows/agent-installer-integration.yaml)
runs the checkout's actual `install.sh` in disposable Ubuntu 26.04/24.04 Linux
containers with real systemd and apt, against a new Compose control plane.
The scripts refuse to run outside an ephemeral GitHub-hosted Linux runner.
They use a published immutable `main-<sha>` release for **both** control plane and
agent, selected from released artifacts (or explicitly via manual dispatch).
The installer downloads and verifies that agent's checksum. This tests the
current script against the named released pair, not unreleased Swift code.

On a pull request it runs when the installer or the fixture changes. After each
main build it runs with the release that build published, so a change to the agent
or to `strato-agent host setup` is tested there, after its merge.

Two scenarios run as jobs of their own. `lib.sh` has what they share.

## `ovn-networking.sh`

The installer with its default options. The site's OVN central service is the
image of [`deploy/ovn-central`](../../ovn-central/README.md), and the script points
each host at it as that page tells an operator to.

- A new host: a control-plane heartbeat at the selected version, and every
  required dependency reported healthy, Open vSwitch, OVN and libvirt among them.
  The host has registered with the site's southbound database. Firecracker and
  the sandbox guest image are left out: the agent asks for both on every host, but
  the installer doesn't install them by default.
- After every run of the installer, `strato-agent host setup --dry-run` finds
  nothing left to change. The installer and the agent each have their own list of
  what belongs on a host, and this compares them on a real one. It fails if a
  checkout changes both, until a published release has the change. The run after the
  main build tells whether they agree.
- A rerun without options keeps the agent's identity and `config.toml`, and
  restarts the agent.
- `strato-agent host setup` on the same host, after it was made to look older (old
  SPIRE agent and CoreDNS, a missing package, settings of FRR and libvirt). The dry
  run lists exactly that and changes nothing, `--automatic` does only the step that
  nobody notices, and `--yes` does the rest without restarting the agent.
- A host that the last stable release set up, with that release's installer and
  agent. The checkout's installer then upgrades both.

## `user-networking.sh`

The installer with `--network-mode user`.

- Ubuntu 24.04, non-root and missing download/checksum preflight refusals;
  the same one-time token must subsequently register successfully without a
  cached bootstrap from any failed attempt.
- Fresh installation through real companion services and SPIRE/mTLS, with a
  control-plane heartbeat at the selected version.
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

## Limits

No VM boots, and no packet crosses a virtual network. The hosts are containers, so
Open vSwitch uses the runner's kernel and not Ubuntu 26.04's. Only x86_64 is
tested. There is no production control plane, host, or persistent state in this
fixture. Do not run its privileged containers on a shared/self-hosted runner.
