# Agent Updates

This page covers how the control plane updates hypervisor agents: version
identity and artifacts, the on-host swap, operator-triggered updates, the fleet
rollout, and the update-only bridge used to cross a protocol major.

An agent's build is desired state. The control plane records which version an
agent should run, the version rides that agent's desired-state sync as
`desiredAgentUpdate`, and the agent converges on it — no SSH, no configuration
management run. A version gets assigned in one of two ways:

- **Fleet auto-update**: enrolled agents are advanced to the deployment's
  target version, by default one agent at a time, with health gating.
- **Operator-triggered**: `POST /api/agents/:id/actions/update` assigns one
  agent now, enrolled or not.

Both write the same field, so they share every mechanism below: the convergence
preconditions, the health budget, the reported blocked/failure reasons, and the
places in the rollout (an in-flight manual update takes one, so by default it
holds the fleet rollout). The agent downloads the artifact, verifies its
SHA-256, atomically swaps its own binary (keeping the old one as
`<binary>.prev`), and exits with a restart code for its supervisor. The update
is proven by registration at the target version followed by fresh inventory and
capability health across a 60-second verification interval. The intent is
durable: it survives a disconnected agent or a restarted control plane.

## Version identity and artifacts

- Agents report their build version at registration
  (`AgentRegisterMessage.version`, baked into release binaries).
- The **target version** is the control plane's own build version, or the
  `AGENT_TARGET_VERSION` override. Comparison is canonical: `v1.2.3` and
  `1.2.3` are equal. Commit-specific `main-<sha>` builds keep their SHA and
  compare as different versions. A `dev` build has no meaningful target and
  never triggers updates.
- Each release publishes an `agent-manifest.json` mapping OS/arch to a tarball
  URL, SHA-256, and the member holding the agent binary. `AgentUpdateArtifacts`
  resolves the manifest at assignment and sync-assembly time. A tagged release
  without a manifest falls back to the `strato-<os>-<arch>.tar.gz` + `.sha256`
  sidecar convention.
- `AGENT_UPDATE_ARTIFACT_BASE_URL` points both at a mirror for air-gapped
  deployments.

### Main-branch bare-host artifacts

Compose and Helm preserve the version baked into the image, even when the image
selector is the moving `main` or `latest` alias. `AGENT_TARGET_VERSION` is the
only explicit agent-target override.

Main builds publish an immutable `main-<12 lowercase hex>` GitHub prerelease
with agent-only `strato-agent-linux-{x86_64,arm64}.tar.gz` archives and checksum
sidecars. Each binary embeds the exact version and full commit SHA. The
schema-v1 `agent-manifest.json` also carries `gitSHA` and `workloadWireVersion`.

- The resolver requires the manifest for main builds; a missing manifest fails
  without guessing a bundle URL.
- The moving `main` alias and short hashes of other lengths need an explicit
  artifact override. A binary that baked only `main` has ambiguous identity and
  needs operator attention.
- An available artifact does not bypass the protocol-major check or the
  [bridge rollout order](#upgrade-order). Publication does not change update
  enrollment or assign an update; an already opted-in rollout follows its
  configured target once that target's artifacts are available.

**Build.** The pinned Swift 6.4.4 compiler uses the native build backend for
static Foundation linkage. XML is compiled from Ubuntu's signed,
security-patched Noble source package with its optional ICU backend disabled,
then linked into the binary. A companion probe exercises Unicode XML/XPath,
JSON, locale/date handling, and FoundationNetworking in a minimal host
container without network requests.

**Publication.** Publication waits for both native Linux probes (Ubuntu 26.04,
no Swift toolchain) and the main image publication barrier. A failed upload
stays draft; retries may repair drafts but compare instead of replacing
published assets. Archive headers are deterministic for a given binary and
commit timestamp; the build is not bit-for-bit reproducible.

**Validating before merge.** The manual `main-tests.yaml` workflow accepts
`validation_scope=agent-artifacts`. It skips the broad suite and Docker source
builds, builds the two native static agents with the same
`deploy/agent/build-release.sh` that main uses, runs the same minimal-host probe
workflow, and assembles the manifest. Its token is read-only; it uploads
seven-day Actions artifacts and never publishes a release or image:

```bash
gh workflow run main-tests.yaml --ref <feature-branch> \
  -f validation_scope=agent-artifacts -f docker_source_build=false
```

Record the run's `headSha` before interpreting results. Download
`agent-downloads-x64`, `agent-downloads-arm64`, and `agent-validation-manifest`
from that run to inspect the archives, sidecars, and commit identity. A
compile-only PR check does not establish that these probes passed.

## The update mechanism (agent side)

`AgentUpdater` (in `StratoAgentCore`) performs the swap:

1. Refuse when containerized (`AgentInstallMode.detect`: the
   `STRATO_INSTALL_MODE` marker or standard container fingerprints). A
   container's binary is an immutable image layer; updates ship as new images.
2. Download into a hidden workspace next to the running binary (same
   filesystem, so the final `rename(2)` is atomic).
3. Verify the artifact's SHA-256 before touching anything.
4. Extract (tarball) or use directly (bare binary), `chmod 0755`, and probe
   the staged binary (`--version` must exit 0).
5. Have the staged agent [check the host](#host-check-before-the-swap).
6. Hard-link the current binary to `<binary>.prev` and start the
   [update guard](#return-to-the-previous-agent) from it.
7. Atomically rename the staged binary into place.
8. The caller stops the agent cleanly and exits with code 75
   (`EX_TEMPFAIL`). The systemd unit that `install.sh` writes uses
   `Restart=on-failure`, so the supervisor starts the new build.

Any failure before the final rename leaves the running binary untouched. It is
reported as `updateFailureReason` and halts a rollout at that agent. The agent
doesn't try the same artifact again by itself, only when somebody assigns the
update again. The time of the assignment (`assignedAtMs`) travels with the
desired update and with the agent's report about it, so both sides can tell a
retry from the attempt before it.

### Host check before the swap

A new version can need more from its host than the one it replaces, such as a
newer Open vSwitch. What an agent needs is listed in the agent itself
(`HostSoftwareCatalog`), so only the new version knows. The running agent
therefore asks the staged binary:

1. `strato-agent update-contract` prints what the staged version can do for the
   one it replaces. Versions from before this command exit with 64 and are
   installed without a host check, so an operator can still go back to one.
2. `strato-agent check-host`, with the options of the running agent, compares
   the staged version's list with the host. It prints what is missing or below
   its minimum version as JSON, and changes nothing.

The check looks at what the host uses: the programs for OVN only with OVN
networking, FRR only where it connects the host to its site, and optional
software such as Firecracker only for its version and only if it is installed. A
version that can't be read is no problem, because the agent reports it after the
update as well. A config that the staged version can't load is one.

A problem that the running agent has too doesn't hold the update back, since the
update doesn't make it worse and may fix it. Anything else is checked once more
after a few seconds, in case a service was just restarting, and then fails the
update with a reason that names each missing program or version.

Between the two, the staged version may [change the host](#changes-to-the-host).
All formats are contracts between versions: fields may be added, never renamed
or removed. A new minimum version belongs in the catalog, where this check finds
it. The first update to a version with this check is still done by an agent
without it.

Running VMs survive the restart: QEMU VMs expose a deterministic per-VM QMP
socket and Firecracker VMs a deterministic API socket, both of which the new
agent process re-adopts.

::: warning
The update endpoint treats sandbox survival across an agent restart as
unproven, and asks the operator to acknowledge it with `force`.
:::

## Observation and decision rules

On a host with working managed Ceph at assignment, registration never contains
the cluster probe, and the first inventory can arrive before the agent knows
its cluster role. A missing probe or an initially healthy, disabled probe
leaves verification pending. A fresh, healthy required probe starts the
60-second interval. A second distinct healthy probe and fresh inventory
are needed to finish it. The control plane ages evidence by receipt time.
Both receipts must fall at or after the end of the verification interval
and at or before the 600-second health deadline. A delayed sweep can accept
them while both remain fresh. A later heartbeat cannot replace missing or
early inventory, and pending probes do not extend the deadline.

Within each target registration the sweep records the last Ceph inspection
sequence it evaluated. A cached heartbeat repeats the same sequence. A
lower or missing sequence cannot advance verification once a sequence has
been received. Older agents use increasing `checkedAt` timestamps until
they send a sequence, so clock corrections can delay their verification.
A new registration resets the comparison, because sequences restart with the
agent's process.

A new disabled probe after verification starts, an unhealthy required
dependency or a lost capability fails the assignment. Host setup and
lost-contact recovery have separate clocks. A required probe confirms that
the host loaded a role. It carries no cluster generation, and the sweep
cannot reconstruct transitions between snapshots.

## Operator-triggered updates

`POST /api/agents/:id/actions/update` (permission: `agent:manage`) assigns the
update and returns **202**. The assignment is durable on the agent row.
Progress is on the agent resource: `updateDesiredVersion` clears on
convergence, `updateBlockedReason` explains what the update is waiting for, and
`updateFailureReason` a terminal failure.

The endpoint:

- Refuses offline agents, agents that have not reported their OS/architecture
  (unless an artifact override is given), and — without `force` — agents
  hosting sandboxes. Hosted VMs need no acknowledgement.
- Refuses an agent **already at the target**, even with `force`. An update
  converges on a version, so reinstalling the same build is not expressible;
  point the agent at a different version instead.
- Needs no auto-update enrollment, and does not create one. Withdrawing an
  agent from auto-update clears the *rollout's* assignment, never an
  operator's.
- Is cancellable: `DELETE /api/agents/:id/actions/update` (or **Cancel** on the
  agent's auto-update card) drops the assignment, the pinned artifact, the
  budget clock, and any recorded failure. Cancelling is not gated on the agent
  being online, because an update that can never converge is usually one whose
  agent is gone.
- Lets system admins override the artifact (`artifactUrl` + `sha256`) for
  air-gapped or one-off builds. Delegated admins may not: an explicit artifact
  is arbitrary code on the host. An override is pinned to the agent row, and
  verification starts only when the agent registers at `targetVersion`.
  A label the binary never reports exhausts the health budget.

## Fleet auto-update

The fleet rollout decides *which* enrolled agent gets assigned next, and when.

### Opt-in

Auto-update is per-agent and default-off: `PATCH /api/agents/:id` with
`{"autoUpdate": true}` (permission: `agent:manage`), or the toggle on the
agent detail page. Withdrawing clears an in-flight rollout assignment, but not
an operator's own.

### Fleet rollout (control plane)

A cluster-singleton sweep (the `agent_auto_update` sweep lock, same Valkey
pattern as the other background sweeps) advances the rollout each heartbeat
tick. All rollout state lives on the agent rows, so any replica can continue
where another stopped.

**Assignment**

- The sweep assigns the target version to **one agent at a time**
  (deterministic name order), only to enrolled, online agents whose platform
  artifact resolves. An agent already carrying an assignment — including an
  operator's — counts as in flight. An administrator can allow
  [several at once](#several-hosts-at-once).
- Artifact resolution runs before taking the candidate's row lock. The sweep
  then reloads and rechecks enrollment, assignment, liveness, version, and
  platform under that lock before writing, so an operator's intervening update,
  withdrawal, or administrative shutdown wins.
- The assignment (`update_desired_version`) rides the agent's desired-state
  sync as `desiredAgentUpdate`. The artifact URL and checksum are re-resolved
  on every assembly, so a long-desired update never carries a stale link.
- Assignment captures a durable baseline of previously working capabilities
  (usable backends and their subcapabilities, networking, sandbox, TPM,
  resolver, metadata, and fresh dependency-gated features) and inventory
  health. Capability gains are allowed. Losing any required capability fails
  the update, without requiring proof that the update caused it.

**Outcomes.** An agent gives its place to the next one only after it registers
at the target and passes post-update verification.

- **Verifying**
  - Target registration must occur after assignment. A fresh observed
    inventory report and dependency snapshot must arrive at or after that
    registration, with an online heartbeat. Registration alone cannot prove
    inventory health.
  - Inventory must be complete and free of manifest degradation, including
    unroutable entries.
  - After the first healthy sweep, the assignment stays in flight for at least
    60 seconds and needs fresh inventory and dependency evidence at the far
    boundary. Every sweep checks the required baseline again; a degraded
    required dependency fails verification even where placement policy
    temporarily permits it.
  - A heartbeat, inventory receipt, or dependency receipt reaching 60 seconds
    old during verification fails the assignment, including a target agent that
    disappears. Re-registration restarts the interval. If an operator action
    restarts a retained assignment's budget clock, verification needs a new
    interval using reports received after that restart.
  - All receipt times use the control-plane cluster clock. The sweep reads
    database time after loading its candidate snapshot; future timestamps fail
    closed.
  - These are sampled health checks, not continuous on-host monitoring.
- **Converged** — the target agent passes the interval with unchanged or
  improved capabilities and healthy inventory. Assignment and verification
  state are cleared and the rollout advances. The final verdict locks and
  re-reads the agent row first, so stale evidence cannot erase a newer terminal
  failure or advance the fleet.
- **Blocked** — the agent reports why it will not act yet (see
  [preconditions](#convergence-preconditions-agent)). Past the health budget
  (10 minutes) the agent is *parked*: its assignment stays, so it converges
  whenever the blocker clears, but the rollout stops waiting on it. A parked
  assignment keeps its baseline and must pass the same interval when it
  eventually registers.
- **Failed** — the agent reported a terminal failure (download, checksum,
  probe, or swap), regressed capabilities or inventory, lost fresh health
  during verification, or exhausted the 10-minute budget without verified
  target health. Version equality never erases a terminal failure. Any failure
  drops the pinned artifact, so a presigned credential does not outlive the
  update that needed it.

**Failure handling**

- A *rollout* failure **halts** the fleet. No further agents are assigned
  until an operator withdraws the failed assignment or the target version
  moves on, which resets stale rollout assignments and failures.
- A *manual* failure does not halt the fleet, and is never reset as stale.
  Cancelling is what clears it.
- To recover: review the agent's capabilities, inventory, and health, perform
  manual recovery as needed (see [agent deployment](../deployment/agents.md)),
  then cancel with `DELETE /api/agents/:id/actions/update` (or **Cancel**).
  Cancellation clears the assignment, failure, and baseline. It withdraws
  verification; it does not prove verification succeeded.
- After cancellation the rollout can advance if no other assignment holds or
  halts the fleet. An enrolled agent still below target can be assigned again,
  so disable its auto-update first if it should stay excluded.
- Same-target reassignment cannot recover a failed verification:
  `POST …/actions/update` refuses a version the agent already runs. A different
  target may be assigned explicitly.
- Disabling auto-update withdraws a rollout assignment and its baseline and
  leaves manual assignments intact. Re-enabling does not restore or retry the
  original baseline, and an agent already at target is assigned again only for its host's setup.
- An assignment with no recorded baseline, or with a degraded inventory
  baseline, fails verification with guidance to review health, recover, and
  cancel.

### Several hosts at once

An agent takes 2 to 2.5 minutes from its assignment to the end of its
verification, mostly because of the 60-second interval and the sweep's 30-second
tick. One at a time, that is a day and a half for 1,000 hosts. Two settings of the
control plane allow more (#2274):

| Setting | Default | Meaning |
| --- | --- | --- |
| `AGENT_UPDATE_HOSTS_AT_ONCE` | `1` | Agents in the whole fleet that may be updated at once, 1 to 100 |
| `AGENT_UPDATE_SITE_PERCENT` | `10` | Share of one site's hosts, 1 to 100. Rounded down, but one is always allowed |

`AgentUpdateWindow` decides who may start. With more than one at once:

- **One host tries each version out alone.** Only after it has passed its
  verification do the others follow. It isn't the network controller of its site if
  another host can go first. A release has an artifact per operating system and
  architecture, so the first host of each further platform is the only one of its
  kind until it has passed.
- **Two network controllers never restart together**, in the whole fleet.
- **A failed rollout update stops new ones**, as with one at a time. Updates that
  have already started go on. At most `AGENT_UPDATE_HOSTS_AT_ONCE` hosts can meet
  the same fault.

`agents.update_verified_version` remembers the version at which an agent last
passed. A version counts as tried out while an agent of the platform still runs it.
An update with an artifact that an operator chose proves nothing. If the first host
fails and its update is cancelled, the next host goes alone again.

A fleet takes about one round for the first host and then one for each
`AGENT_UPDATE_HOSTS_AT_ONCE` hosts, as long as the sites' shares leave room. With 2
to 2.5 minutes a round, 1,000 hosts take about two hours with 20 at once and 50
minutes with 50. A blocked host keeps its place for up to 10 minutes.

Each assignment counts the places again in its own transaction, under the
`agent_update` advisory lock. So the limits also hold while Valkey is away and every
replica sweeps, and a replica that takes over finds all it needs in the database.

The limits are for what the sweep starts. An operator's own update is never
refused because of them. A parked agent has no place, so it may restart while
others do, once its blocker clears. No new agent starts until it is done. Hosts
that only need their setup brought up to date, with an agent that is current, still
take turns one by one.

### Convergence preconditions (agent)

On each sync carrying a `desiredAgentUpdate`, the agent evaluates
(`AutoUpdateGate`), in order:

1. **Not containerized** — permanent for the install; reported so the
   operator can un-enroll the agent.
2. **No in-flight reconcile work** — the update runs as its own step once
   the per-VM lanes have drained; a busy agent waits for a later sync.

Running VMs are not a precondition: they are re-adopted after the restart.

3. **The last update is decided** — its guard still needs the previous binary,
   which the next update would replace.

A blocked agent reports the current reason on its observed-state reports
(`agentUpdateStatus`) and re-evaluates every sync. A failed artifact is
attempted once for each assignment, so the agent neither loops downloads
nor restart-loops on a binary that reports the wrong version. The failure is
pushed immediately, so the rollout halts on the real error instead of a timeout.

### Changes to the host

A new version can expect more from its host than the one before it. The agent
makes the changes that nobody notices itself (the steps of `strato-agent host
setup --automatic`, see [host setup](agent-dependency-management.md#host-setup)).
It may do so only while `DesiredStateMessage.hostSetupPermission` is there. The
control plane sends that to the agent whose turn it is, if auto-update is on for
it. A manual update of any other agent changes only the agent. Hosts with
`mode = external` are never changed, and neither is a host where the agent
doesn't run as root.

- **During an update** the staged binary does it, after it has shown that it runs
  and before it [checks the host](#host-check-before-the-swap). So the check
  sees the changed host, and a too old Open vSwitch still stops the update. The
  changes only add to what the previous version needs, so they stay if the update
  goes no further.
- **After an update** an agent does what is left on its own host. That covers an
  update by an agent that couldn't do it yet. Once no agent needs an update, the
  sweep also gives each host that is behind a turn, as an assignment of the
  version it already runs. The agent doesn't restart for that, so a new CoreDNS
  answers from the agent's next start.
- The update has converged only once nothing automatic is left. The 60 seconds of
  verification start after that.
- Setup has a budget of its own, 30 minutes, because it can download more than
  100 MB. The agent says that it is at it (`setting_up_host`), so it is never
  parked meanwhile, and the 10 minutes of the health budget start after it.
- A host changes only while its agent has a place in the rollout, so by default one
  at a time. The rollout goes on without a parked agent, so that one may change its
  host only while no other agent has its turn. If it updates meanwhile, its host
  gets a turn later.
- The agent looks at the permission again after the download, because an operator
  can turn automatic updates off meanwhile.
- A host that the installer didn't set up is left as it is and doesn't hold the
  update up. If the written down choices can't be read, the update stops.
- A failure is a failure of the update and halts the rollout. Each assignment
  makes one attempt, so cancelling a failed one makes the sweep try again.

`DesiredStateMessage.desiredAgentUpdate` being absent means "no opinion", never
"downgrade".

### Preview

Only the new version knows what it changes on a host, so each host asks it
(#2136). Nothing is stored in the release for this, and the control plane keeps
no list of its own.

1. `POST /api/release/actions/check-hosts` (`platform:checkRelease`) writes a
   question to `agents.update_preview` for every online host that is behind and
   offers `host/update-preview-v1`. It is about the new release if there is one,
   and otherwise about the version that agents should run.
2. The question goes out as `DesiredStateMessage.previewed_agent_update`. It is a
   `DesiredAgentUpdate`, but nothing is installed for it, and
   `assigned_at_ms` names the question.
3. The agent downloads and verifies that build as for an update, runs
   `host setup --dry-run --json` and `check-host` from it, and removes it.
4. The answer comes in each heartbeat as `update_preview`. The control plane
   stores it if it fits the question, and then stops asking. After 10 minutes
   without an answer the check counts as failed.

`GET /api/release/hosts` (`platform:readRelease`) puts the answers together with
what the restart itself stops, and asks nobody. An answer about another version
isn't shown. An agent makes one attempt for each question.

An obstacle names the step of the host setup that clears it, which the new
version says in `HostSetupChange.clears`. If Strato makes that step itself during
the update, the obstacle isn't shown. It is shown when the update doesn't set the
host up first: without automatic updates, and for a parked update while another
host has its turn.

### Return to the previous agent

A new agent that doesn't start, doesn't connect or fails its health check is
replaced by the one before it, without anybody logging in to the host. The new
agent can't do that itself, and a control plane that it doesn't reach can't
either, so a third program does: the **update guard**. It is the previous
binary, `<binary>.prev update-guard`, running as a systemd service of its own
(`strato-agent-update-guard.service`, named after the agent's unit). The agent
that installs an update starts it before the swap, and it removes itself once
the update is decided. It survives a reboot, and carries on where it was.

The guard and the agents share two small files in `.agent-update/` under the
agent's VM storage directory:

- `trial.json`: which update is on trial and how it ended. Written by the agent
  that installs the update, then by the guard.
- `progress.json`: how often the new agent started, how often it was in contact
  with the control plane, which start was in contact last, and what the control
  plane said about it. Written by the new agent.

Agents of different versions read these files, so fields can be added but not
renamed or removed.

A third file, `control-plane.json`, is only for the guard. It says how the agent
that installs the update reaches the control plane, because part of the agent's
config can be in the environment of its service, which the guard doesn't have.

The guard keeps `guard.json` for itself: which starts of the new agent it has
judged, and which of them don't count because the host had no identity. A guard
that starts again, for example after a reboot, doesn't judge them anew.

**When the guard goes back** (`AgentUpdateJudge`)

| What it sees | Time |
| --- | --- |
| The new agent didn't get through its config and its saved state | 3 minutes |
| The new agent isn't connected, although the control plane answers the guard | 5 minutes |
| The new agent had to be started five times | at once |
| The control plane says that the new version failed its health check, or refuses to register it | at once |

It then puts the previous binary back, restarts the agent and removes itself.
The previous agent reports `went back to <version> because the new version …`
as the failure of the update, which halts a rollout, and doesn't install that
artifact again until somebody assigns the update again.

**What doesn't count against the new agent**

- *A control plane that is away.* The guard asks the control plane for the
  [bridge exchange](#stable-bridge-exchange), with the agent's own SVID. Only
  while that works does the time to connect run.
- *A host without an identity*, because SPIRE is down. The guard then can't get
  an SVID either.
- *An agent that an operator stopped.* The clocks start when it runs again.

**When the new agent stays.** Each desired state carries an `AgentUpdateReview`:
`PENDING` during verification, `KEEP` after it, and `GO_BACK` if the new version
regressed. `GO_BACK` needs evidence from the new version itself: lost
capabilities, a broken inventory, or missing reports while its heartbeats
arrive. A failure that says nothing about the version, such as a missing
baseline, is `KEEP` and left to an operator. An agent that has been connected
for 15 minutes without an answer stays too, because a control plane from before
the review never gives one. Assigning another version also ends the trial.

**A control plane outage during an update.** An agent that didn't register in
time, or disappeared during verification, is recorded as failed with the cause
`lostContact`. When it registers at the target after all, that failure is
withdrawn, the rollout continues, and verification gets its full time again.

**Where nothing goes back by itself.** The previous binary stays at
`<binary>.prev` for an operator in these cases:

- The agent doesn't run as a systemd service (macOS, or started by hand).
- The new version is from before the guard, so it wouldn't report its progress.
- The update was installed by an agent from before the guard. The first update
  to a version with the guard is such an update.

**State on disk.** The previous agent has to read what the new one wrote in the
meantime. Its files may gain fields, but must keep the ones that the previous
release needs; `StateFileCompatibilityTests` checks that against recorded files.

## Stable bridge exchange

`GET /agent/update/v1` lets an agent and a control plane on different protocol
majors still deliver an already assigned update. Agents and control planes with
different majors cannot open a workload session (see
[wire protocol](./wire-protocol.md#versioning)).

**Contract.** The frozen JSON response contains `exchangeVersion: 1`, the
control plane's `workloadWireVersion` (its protocol major), and an optional
artifact (`targetVersion`, `artifactURL`, `sha256`, `artifactKind` as
`binary`/`tarball`, optional `tarballMember`). It carries no workload
envelopes, resources, or newly issued credentials, and creates no workload
registration session. Changes to the workload contract must preserve this
exchange; an incompatible change to the exchange needs another path and another
staged bridge release.

**Control plane.** The route uses the SVID mTLS identity, trust-domain mapping,
workload registry, and administrative revocation checks. It looks up the
authenticated agent's existing assignment and reuses artifact resolution. It
never assigns an update, enrolls an agent, or makes a disconnected agent
eligible for a manual update. With no assignment it returns no artifact.
Authentication errors and malformed exchanges fail closed.

**Agent.** The agent authenticates the server's exact configured control-plane
SPIFFE ID with the same verifier as its WebSocket. Each probe derives client
credentials and peer-domain roots (including federation) from one fresh SVID
snapshot. The bridge requires HTTPS, does not follow redirects, bounds the body
to 64 KiB and the whole request to 15 seconds, and closes the connection on
completion, cancellation, or failure.

The agent probes this route before registration:

- **Majors match**: ordinary registration, desired-state polls, and status
  reports.
- **Majors differ**: the agent stops workload polling, sends no registration or
  update status report, and applies only the staged artifact through
  `AgentUpdater`, with SHA-256 verification and the local restart gates.
- A `404` from a control plane without the route falls back to ordinary
  registration, which succeeds only when majors match. An unverified `404`, or
  a `403`, never enables the fallback.
- A failed probe during network capability refresh leaves the existing
  workload session and its poller active.

Every desired-state poll also sends `Strato-Workload-Wire-Version` with the
agent's protocol major. A mismatch returns `409` before workload assembly, so
a poll that survives a control-plane cutover is refused.

### Upgrade order

Use this to cross a protocol major.

1. **Stage the bridge.** While majors still match, confirm every node runs a
   bridge-capable binary. A binary without the bridge does not learn it from a
   server change: update it while matching, or install it out of band.
   Containerized agents need replacement images.
2. **Assign the next release** to the agents while they are online and
   matching. If the deployment target has not changed yet, use the explicit
   override fields (`artifactUrl`, `sha256`, `targetVersion`, `artifactKind`,
   `tarballMember`) with the `agent:updateArtifact` permission. The sandbox
   `force` acknowledgement still applies. Assignment may start the upgrade
   immediately; an updated agent waits in update-only mode against the older
   control plane. Do not rely on the fleet sweep to assign updates to agents
   that are already disconnected.
3. **Replace the control plane** with the target release, within the
   assignment health budget. Agents still on the old build obtain their staged
   assignment through the bridge; already-updated agents register once majors
   match.
   On Docker Compose, [`./update.sh`](../deployment/docker-compose.md#updating)
   asks the new version about every agent first (`App update-check`), and stops
   if one speaks another major and isn't assigned this version yet.
4. **Verify** each agent re-registers at the target. A skewed node logs that it
   is in update-only mode; the server logs its identity, both majors, and
   whether an assignment is available. A missing assignment, failed
   verification, or blocked restart requires operator intervention.

An agent that waits in update-only mode counts as connected for the update
guard: that the control plane isn't ready for it yet is no fault of the new
version.

### Rollback order

Keep a verified previous bridge-capable artifact or `<binary>.prev`. While the
peers still match, assign the rollback artifact before replacing the control
plane with the corresponding older release. Either side then waits in
update-only mode until majors match again. A disconnected node with no
assignment needs out-of-band installation. Only the
[update guard](#return-to-the-previous-agent) downgrades an agent by itself, and
schema rollback safety is a separate deployment requirement.

## Observability

- `strato_agent_auto_update_assignments_total`, `..._converged_total`,
  `..._failures_total{reason}` (`agent_reported` | `health_budget` |
  `post_update_health`), `..._parked_total`. `assignments_total` counts what the
  fleet rollout assigned; the rest are recorded by the sweep and cover
  operator-assigned updates too.
- Version transitions log at `notice` on registration ("Agent re-registered
  with a new version") and on every rollout state change. Blocked reasons and
  failures surface on `AgentResponse`
  (`updateBlockedReason`/`updateFailureReason`) and in the UI;
  `updateAssignmentSource` says whether the rollout or an operator assigned the
  update.
