# Wire Protocol (StratoShared)

This page describes the contract between agents and the control plane: the
Protobuf envelope, capability negotiation, the message catalog, and the
desired/observed reconciliation messages.

The schemas live in `shared/proto/strato/agent/v1` (`workload.proto`,
`compatibility.proto`). SwiftProtobuf generates checked-in Swift messages under
`shared/Sources/StratoShared/Generated`; handwritten extensions hold validation
and domain behavior.

## Envelope and encoding

Agent WebSockets carry binary Protobuf `AgentEnvelope` frames (`MessageEnvelope`
in Swift) with a typed `oneof` body. HTTP desired-state polling carries the same
envelope as `application/protobuf`. Console and exec payloads are bytes, not
base64 text. JSON or text workload frames are rejected. A frame is at most
16 MiB (`AgentTransport.maxWebSocketFrameSize`).

Replica forwarding relays the original binary frame instead of decoding and
rebuilding it, so unfamiliar additive fields survive the relay.

JSON remains the representation at storage, public API, browser, guest, and
auxiliary HTTP interfaces. Explicit codecs preserve their dates, enum names,
union shapes, integers, and base64 values; ProtoJSON is not a substitute.
ETags hash a canonical semantic representation with volatile fields excluded,
never the raw Protobuf serialization.

## Versioning

The protocol major is **1** (`AgentProtocolCompatibility.major`). Compatible
schema additions do not change it. Peers with different majors cannot open a
workload session; only the [update-only bridge](#update-only-bridge) works
across majors.

Behavior that a peer may lack is gated by a **capability**: an immutable string
ID, not an ordered version.

- Registration carries each side's offer. The agreement is the intersection,
  bound to one registration session.
- The binding is written once. Re-registering on the same session with a
  different offer is refused, and every desired-state assembly re-reads the
  session's agreement.
- Unknown advertised capability names are ignored.
- An envelope's `required_capabilities` must all be in the agreement before any
  mutation or generation acknowledgement. An unsupported desired-state snapshot
  is rejected as a whole: unsupported resources are never filtered out of an
  authoritative inventory. The same rule applies at admission, assembly, and
  delivery, including HTTP polls served by another replica.
- Protocol support says nothing about whether a host has the hardware or
  services to realize a feature.

### Capabilities

| Capability | The agent… | Without it |
|---|---|---|
| `node-dependency/host-runtime-v1` | reports the `host_storage`, `qemu_img`, `firecracker`, and `sandbox_guest_image` dependency IDs and the `firecracker_placement` and `sandbox_placement` capabilities on heartbeats | must not report them: the enums are closed |
| `node-dependency/site-uplink-v1` | reports the `site_uplink` dependency on heartbeats | must not report it |
| `node-dependency/companion-software-v1` | reports the `coredns` and `alloy` dependencies and the `telemetry` role on heartbeats | must not report them |
| `network/nat64-v1` | applies the site's translation settings and reports local Tayga readiness | upgrade before enabling NAT64 or joining a site that uses it |
| `network/site-uplink-v1` | takes its uplink from `site_uplink`, including `announced_networks` | ignores the field; the control plane lists such hosts |
| `network/uplink-addresses-v1` | applies a network's `uplink_address` fields | ignores them; the control plane reports the shared address instead of the assigned one |
| `network/uplink-switch-move-v1` | moves routers when `uplink_move_attempt` goes up, and reports `uplink_switch` | a site starts the move only when all its agents have it |
| `network/peered-site-v1` | exchanges routes with the other hosts of a peered site | can't join such a site through the API, and is never a gateway host there |
| `network/bgp-site-v1` | announces the site's addresses and `announced_networks` upstream at a BGP site | same as above, for BGP sites |
| `workload/vm-guest-identity-v1` | acts on a VM's `guest_identity_enabled`: adds the vsock device and delivers the identity daemon's installer | the scheduler never places such VMs there |
| `sandbox/streams-v1` | carries [sandbox streams](#sandbox-streams) to a TCP port | the control plane sends no stream messages |
| `sandbox/files-v1` | also opens sandbox streams to files (`write_files`, `read_files` targets) | those targets are not sent |
| `sandbox/disk-size-v1` | gives a sandbox the root disk size in `SandboxSpec.disk_bytes` | the control plane does not place a sandbox that asks for a size there |
| `storage/ceph-image-base-v1` | imports and removes the stored images that Ceph volumes are cloned from | is given none, and ignores a volume source's `image_base_volume_id`: it imports the image |
| `storage/ceph-live-clone-v1` | clones a Ceph volume while a VM writes it | the control plane refuses the clone |
| `storage/volume-restore-v1` | applies a volume's `restore` | the control plane refuses the restore |
| `storage/volume-snapshot-export-v1` | exports volume snapshots to the control plane's object store and creates volumes from such copies | — |
| `storage/ceph-cluster-v4` | takes part in the Ceph cluster that Strato runs at its site: follows `ceph_cluster`, reports the same field, and may report the `ceph_cluster` dependency with its `ceph_cluster_host` capability | its host can't be one of the cluster's |
| `host/update-preview-v1` | looks into the version in `previewed_agent_update` without installing it, and reports `update_preview` on heartbeats | is never asked; the Updates page says its agent is too old |
| `storage/ceph-observer-v1` | looks at a cluster that an operator connected, as `ceph_observer` asks | is never sent the field |
| `storage/ceph-object-gateway-v1` | as a cluster's storage controller, runs the S3 gateway in `ceph_cluster`'s `object_gateway` | ignores the field; the control plane sets up no gateway while the storage controller is such an agent, and doesn't make one the storage controller of a cluster that has or had a gateway |
| `storage/object-storage-v5` | manages its site's S3 gateway, as `object_storage` asks, and reports the same field | is never chosen to manage one |
| `storage/service-bucket-roles-v1` | with v5 and `manages_service_roles`, reconciles service roles including removals | receives no service subjects and cannot confirm service role changes |

The control plane sends `ceph_cluster`, `ceph_observer` and `object_storage` only
to agents that have the capability. `ceph_observer` and `object_storage` carry
credentials, so only one agent of the site gets each. In `ceph_cluster`, only the
storage controller's copy has the projects' keys and those of the S3 gateway. Registration precedes the agreement, so the registration
message never carries capability-gated dependency values; heartbeats do.

### Presence, enums, and identifiers

- Collections with authority or optionality use message wrappers. A missing
  section means no opinion where allowed; an explicitly empty section is
  authoritative. Missing mandatory sections fail validation.
- Generated `optional<Property>` accessors expose this as Swift optionals:
  `message.optionalDnsZones?.values` distinguishes an absent section from an
  empty list. Assigning `nil` clears presence; assigning `false`, zero, or an
  empty value preserves it.
- Enums are closed by default. Validators reject unspecified and unrecognized
  values, failing the whole message, so a sender may use a new value only after
  a negotiated capability says the peer understands it.
- Observation-only enums with an explicit `UNKNOWN` case are marked `// Open:`
  in the schema. An unrecognized value decodes as that fallback, so adding an
  observed status needs no capability.
- UUID strings are validated and canonicalized (case-insensitively) in nested
  messages at encode/decode boundaries, without dropping unknown fields.

### Schema development

Install task-local tools and run the same checks as CI:

```sh
bash scripts/protocol/install-agent-protocol-tools.sh
source .build/agent-protocol-tools/env.sh
bash scripts/protocol/agent-protocol.sh generate
bash scripts/protocol/check-agent-protocol.sh origin/main
```

Tools are pinned to Buf 1.73.0 and SwiftProtobuf 1.38.1. Ordinary builds use the
checked-in generated sources and do not need Buf. The checks enforce formatting,
STANDARD lint, FILE breaking rules, the frozen v1 descriptor
(`shared/proto/baseline.binpb`), generated-output consistency, and the
independent peer fixtures in `tests/agent-protocol-peers`.

Rules:

- Field semantics live beside their declarations in `workload.proto`. The
  `Required:`, `Optional:`, and `Format:` annotations drive generated validation.
- `generate-agent-protocol-accessors.py` generates the optional accessors and
  the field projections used by the JSON codecs. Do not hand-edit generated code;
  regenerate after rebasing instead of resolving conflicts in it.
- `shared/proto/legacy-json-mapping.json` lists the messages that have a JSON
  codec and the field names or representations that differ from schema-derived
  defaults. Change it when a stored or public JSON shape needs an exception.
- Never reuse field numbers or removed names; reserve them.
- A passing schema diff cannot prove that an acknowledgement or default still
  means the same thing. Semantic changes need a capability and behavioral tests.
- An intentionally incompatible change needs a new protocol major and an
  explicit migration.

## Message catalog

`workload.proto` defines the envelope body cases. `MessageType` provides their
application-facing names, used below.

**Control plane → agent**

| Message | Purpose |
|---|---|
| `agent_register_response` | Registration reply: assigns the agent's DB UUID and name, returns the negotiated protocol agreement and session |
| `desired_state` | The authoritative `DesiredStateMessage`, delivered as the body of the [long-poll](#one-transport-the-long-poll) response |
| `console_connect`, `console_disconnect`, `console_data` | Console session control and input. `console_connect.stream` picks the serial console (default) or the VNC framebuffer |
| `guest_exec_start`, `guest_exec_input`, `guest_exec_resize`, `guest_exec_close` | Exec into a VM or sandbox; start carries `resourceKind`, `resourceId`, and the required `sessionKind` (`interactive` or `recorded`) |
| `sandbox_stream_open`, `sandbox_stream_data`, `sandbox_stream_window`, `sandbox_stream_close` | A byte stream to something inside a sandbox ([below](#sandbox-streams)) |
| `guest_exec_recorded_ack` | Retires one terminal recorded-session snapshot after the control plane durably commits or deliberately discards its outcome |
| `success`, `error` | Unsolicited, uncorrelated notices. The agent never sends them |

Everything the control plane sends is the sync, live byte-stream control, or
the retirement acknowledgement for recorded exec state. There are no imperative
lifecycle, network, volume, or snapshot messages: all of that is level-triggered
from `DesiredStateMessage`.

**Agent → control plane**

| Message | Purpose |
|---|---|
| `agent_register` | Handshake: hostname, version, capabilities, resources, hypervisor support, architecture/OS, `sandboxCapable`, `sandboxNetworkingCapable`, `metadataServiceCapable`, protocol offer |
| `agent_heartbeat` | Periodic resource usage, host telemetry, counts of how the guests' certificates are doing, and the host's network ports |
| `agent_unregister` | Graceful disconnect with a reason |
| `observed_state` | Level-triggered `ObservedStateReport`: VM/sandbox observed state, resources, agent-update status, optional per-VM `guestInfo` from qga, and optional per-VM balloon `memoryStats` |
| `vm_log`, `sandbox_log` | Log lines destined for Loki |
| `console_connected`, `console_disconnected`, `console_data` | Console session lifecycle and output |
| `guest_exec_started`, `guest_exec_output`, `guest_exec_exit`, `guest_exec_closed` | Guest exec stream events |
| `sandbox_stream_opened`, `sandbox_stream_data`, `sandbox_stream_window`, `sandbox_stream_close` | The agent's side of a sandbox stream |
| `guest_exec_recorded_state` | Full bounded stdout/stderr and running, exited, or closed state for a recorded session; running inventory and terminal outcomes are re-offered after registration |

Nothing in the agent → control plane direction is a generic reply.

### Sandbox streams

An agent that offers `sandbox/streams-v1` can carry byte streams to targets
inside its running sandboxes. The control plane picks a `sessionID` and sends
`sandbox_stream_open` with the sandbox, the target, and its receive window. The
target is a oneof: `port` is a TCP port on the sandbox's loopback;
`write_files` and `read_files` need `sandbox/files-v1`. The agent answers
`sandbox_stream_opened` with its own window once the target is connected, or
`sandbox_stream_close`.

Then either side sends `sandbox_stream_data`, never more bytes than the other
has allowed. A receiver allows more with `sandbox_stream_window` as its reader
takes bytes. `end` on a data message ends that direction only.

`sandbox_stream_close` ends the stream. Only the reason `finished` means that
everything was delivered; every other one (`refused`, `unavailable`,
`unsupported`, `failed`, `cancelled`) is an error, and so is losing the
socket. Streams do not survive a reconnect. `FlowControlledStream` in
StratoShared implements the windows for both ends.

A new kind of target needs a capability of its own, because an agent that does
not know it refuses the message.

### Recorded exec reconnect state

`GuestExecRecordedStateMessage` is a complete level-triggered snapshot, never
an output delta.

- `stdout` and `stderr` contain the full byte capture retained by the agent,
  with a combined ceiling of 1,048,576 bytes.
- `truncated` is true when bytes exceeded that ceiling or when the channel
  closed without an authoritative `exec_exit`.
- The agent advances a per-session `revision` whenever the state changes;
  PostgreSQL compare-and-write rules prevent a delayed replica from replacing a
  newer snapshot.
- Status determines the terminal fields: `running` has neither `exitCode` nor
  `reason`; `exited` has an exit code and no reason; `closed` has a normalized
  reason and no exit code.

After registration, an agent offers every recorded session it still holds.
Running state tells the control plane the command survived the socket
interruption. An exited or closed snapshot is replayed until
`guest_exec_recorded_ack` says the control plane durably committed or
deliberately discarded the outcome. Only terminal snapshots are acknowledged
and retired. The acknowledgement is keyed by `sessionId`; its `requestId` is a
log handle, not a request/response correlation. Recovery is in-memory and
same-agent-process only: it does not survive an agent or host restart.

## The reconciliation contract

`workload.proto` defines the desired/observed state sync and its field
semantics — the core of the control loop described in
[overview](./overview.md). `ReconciliationProtocol.swift` holds the Swift domain
behavior and JSON codecs.

### Desired state

- `DesiredVMStatus`: `running` / `shutdown` / `paused` / `absent`. It is a
  goal, never a report — there are no transitional or diagnostic cases.
  Validation is strict: misreading a desired status could stop or delete a live
  VM, so an unspecified or unknown value fails before reconciliation.
  `isSatisfied(by:)` encodes convergence rules — `.shutdown` is satisfied by an
  observed `.shutdown` *or* `.created`, and `.absent` is only ever confirmed by
  the VM's omission from the observed set.
- `DesiredVMState`: the VM's ID, pinned `hypervisorType`, full `VMSpec`,
  desired status, a **generation** counter, optional `imageInfo` whose download
  URLs are control-plane-relative paths the agent fetches over SVID mTLS
  (nothing in them expires), optional `metadata` (`InstanceMetadata`, the
  content the agent's link-local metadata service serves to the guest), and two
  **edge nonces**: `rebootGeneration` and `restore` (a `DesiredRestore` of a
  nonce plus the checkpoint it names). Both are counts of requests, so absence
  is inert. The agent acts only when one outranks what it recorded in
  `VMManifestStore`, and adopts a missing record instead of reading it as zero.
- `DesiredSandboxState` mirrors it for sandboxes, with an optional registry
  credential and its own `restore` nonce. `restoreFrom` is different: it is a
  fork's *create strategy*, read only while the sandbox is absent.
- `DesiredNetworkState` reconciles OVN logical networks: switch, subnets,
  gateways, per-project `routerKey`, SNAT, DHCP, and an optional `floatingIPs`
  list (external→fixed address mappings plus `vmId`/`nicIndex` for the NIC's
  port, realized as `dnat_and_snat` rules).
- `DesiredAgentUpdate` is the declarative agent-update target.
- `DesiredDNSZone` is the DNS half of the network carrier: a zone's id, name,
  attached network ids, its effective records as
  `DesiredDNSRecord(name, type, values, ttl)`, and a `recordsHash` the agent
  stamps on the realized row so an unchanged zone costs no OVSDB transaction.
  Records are assembled fleet-wide — the one list in the sync that is not scoped
  to the receiving agent's own workloads, because a zone's names span every
  agent's VMs. It is sent to the topology authority (which writes the OVN `DNS`
  rows) and to any agent running a local NIC on an attached network (which
  renders the zone into that network's resolver).

### Desired volumes

`DesiredVolumeState` carries a volume's id, desired status (`present`/`absent`;
a volume has no run state), a generation, its desired size and format, an
optional **create strategy**, and an optional attachment.

It carries no pool and no disk reference. Placement is expressed by *which
agent's sync the entry appears in*. The agent owns storage layout, so the typed
disk attachment originates on the observed report.

`DesiredVolumeSource` is the create strategy: `blank`, `image`, or `clone`. The
agent consults it *only* when it does not already hold the volume, so a replayed
sync cannot re-clone over live data. Its `kind` is a string, so an unrecognized
strategy fails that one volume — surfacing as its `lastError` — instead of the
whole message.

`DesiredVolumeAttachment` names the VM and the slot. Attachment is a field of
the entry, not a status, so "present, but the attach failed" is representable
and size moves independently. The same columns are projected into
`VMSpec.volumes`; the volume lane is authoritative for realizing an attachment,
and `VMSpec.volumes` rebuilds the same disk set at boot.

`restore` is a volume's edge nonce: a `DesiredRestore` of a count and the
snapshot to put the data back to. The agent restores when the count is higher
than the one stored beside the data, and reports the stored one as
`restore_generation`. A report without the wanted count doesn't satisfy the
volume's generation. See [storage](storage.md#restoring-a-volume-from-a-snapshot).

`ObservedVolumeState` reports presence, the agent-chosen `DiskAttachment`, the
volume's actual `sizeBytes`, the VM attachment, and the usual convergence
fields. The control plane persists the disk attachment without interpreting it
and projects it into `VMSpec.volumes`. An agent that cannot enumerate its volume
store omits `volumes` from the report instead of claiming an empty inventory,
and the control plane then does nothing for that family. So does an agent that
just started and has no desired state yet: it finds Ceph volumes by the ids in
it, and a list without them would claim that they are gone.

### Desired snapshot artifacts

`DesiredSnapshotState` carries one artifact's id, its **kind** — a volume
snapshot, a VM checkpoint, or a sandbox snapshot — the parent it was captured
from, a desired status (`present`/`absent`), a generation, an optional
**capture strategy**, and an optional **export**.

The three families share one kind-tagged list because the diff, the generation
guard, and absence confirmation are identical; only the backend that writes the
bytes differs. They remain three tables on the control plane.

Like a volume's entry it carries no path and no size: the agent owns artifact
layout and is the only party that can measure what it wrote.

`DesiredSnapshotCapture` is the create strategy — a sandbox's resume/stop mode,
a volume's attached-VM hint. The agent consults it **only** while the artifact
is absent from the host, so a replayed sync never re-checkpoints a running
guest over the point in time the user is holding. Checkpoint-and-stop writes
both halves in one transaction: the capture mode here, and the lasting intent
on the *sandbox's* own desired status.

`DesiredSnapshotExport` says "this artifact should also exist in the control
plane's object store". The agent converges it by streaming each artifact to an
upload slot (`SnapshotArtifactTransfer`).

- A volume snapshot's export has no slots, because the number of files is not
  known in advance. It names only the snapshot to compare with, and the agent
  uploads to `/agent/volume-snapshots/:id/exports/:attempt`
  (`VolumeSnapshotExportRoutes`).
- A volume made from an export carries the export's ID as its source, and the
  agent reads the files from `/agent/volumes/:id/source`.
- Dropping the field plans nothing. Withdrawing an exported copy is the control
  plane's own object-store bookkeeping.

`ObservedSnapshotState` reports presence, whether this host has finished
exporting, the usual convergence metadata, and `ObservedSnapshotFacts`: the
footprint, hypervisor version, device nodes, fork layout, and CPU template.
Reports are re-sent on every heartbeat, so a dropped socket loses nothing.
Every fact is optional and nil means *unknown*, never zero — an unmeasured
footprint must not become a free one in quota accounting.

`ObservedSnapshotFacts` carries two sizes:

| Field | Measured | Used for |
|---|---|---|
| `sizeBytes` | once, at capture | a VM checkpoint's machine state, a sandbox snapshot's archive |
| `currentSizeBytes` | on every report | volume snapshots; nil means the agent does not re-measure |

The control plane exposes the live figure for observability and billing. The
storage quota keeps the parent-sized admission bound reserved as the snapshot's
upper bound.

An agent that cannot read its snapshot record file omits `snapshots` from the
report instead of claiming an empty inventory.

### Live migrations

`DesiredStateMessage.migrations` lists the live migrations an agent takes part
in, as the full set, and `ObservedStateReport.migrations` says how far each has
got on that side. An agent that does not advertise `supports_live_migration` is
never named in one.

The entry carries a role, the exact SPIFFE id of the other agent, and a
directive. The target's entry also carries the VM and its volumes as the target
will own them, because neither is in its `vms` or `volumes` until ownership has
moved. A VM that is listed here is out of reach of ordinary reconciliation on
that agent, so the two lists may disagree for a moment without harm. The messages the two agents exchange with
each other are theirs alone (`LiveMigrationMessages.swift`), with their own
version number.

### Generations

Each desired record carries a monotonic per-resource `generation`, bumped by
the control plane on any spec or status change. The agent records the last
generation it applied and ignores older ones, so dropped, replayed, or
reordered syncs can never roll a resource backward.

The observed side reports:

- `observedGeneration`: what it last converged toward.
- `convergencePhase`: a progress string.
- `lastError` with `failedGeneration`: the control plane marks a resource
  degraded only when `failedGeneration` matches the current generation, so a
  stale error is never attributed to a newer change.
- `failureClassification`: the agent's retry category. A `.blocked` report
  retains desired state and its convergence deadline while surfacing the
  remedy, so a later success can settle the same generation. If the deadline
  expires first, the stuck-convergence sweep preserves the remedy while
  terminally resolving the mutation and emitting its failure outcome. A report
  without the field is treated as a terminal failure.

### One transport: the long-poll

The agent **fetches** its desired state with a long-poll
`GET /agent/desired-state` on the same Envoy SVID-mTLS listener that carries
image downloads, scoped by the forwarded SVID identity. This is the only
desired-state transport. Contentless Valkey doorbells wake parked polls;
periodic unconditional fetches recover missed notifications.

The request carries the negotiated session ID in `Strato-Agent-Session`. A
missing, stale, or superseded session is rejected with `409` before assembly,
and so is a poll from an administratively offline agent.

The response body is a full envelope wrapping a `DesiredStateMessage`, so a
fetched payload takes the agent's ordinary inbound dispatch path and lands on
the `.desiredState` serialization lane.

**Conditional requests are an optimization and never a gate.** The response
carries an `ETag`: a SHA-256 digest of the assembled payload with per-assembly
noise (correlation ids, timestamps, freshly minted registry tokens, re-resolved
artifact URLs) normalized out. A poll that presents a matching `If-None-Match`
parks server-side until a doorbell fires or the hold window expires, then
answers `304`. The agent also re-fetches **unconditionally** on a slow timer,
sending no validator, and the control plane must answer that with a full
payload. That is the correctness invariant: a wrong ETag can cost only latency,
never convergence.

### Level-triggered, full-list sync

`DesiredStateMessage` carries the **complete** desired lists (`vms`,
`sandboxes`, `networks`) for the agent, plus `networksAuthoritative`, the
site controller's `networkControllerEpoch` fencing token and its site (see
[networking](networking.md#handover-fencing)), and `syncId` for tracing. Semantics:

- Anything omitted from the list should not exist on the agent — but omission
  is not the *instruction* to remove it. See
  [Omission is not teardown](#omission-is-not-teardown).
- Identical syncs diff to nothing; the message is safe to drop, replay, or
  reorder (generations guard the reorder case).
- A nil `volumes` or `snapshots` field means "the sender said nothing about
  that family" and is never planned against. `dnsZones: nil` means "not the
  topology authority". Silence is never an instruction to tear down.

`ObservedStateReport` is the mirror image: the full observed VM/sandbox sets
plus current resources, sent level-triggered from the agent.

`ObservedStateReport.confirmedAbsences` adds the reason for some omissions:
artifacts the last sync wanted `.absent` that the agent has verified are gone,
each with the generation it answers. Omission still confirms a deletion. The
confirmation is evidence for the control plane's
[inventory guard](control-plane.md#observed-inventory-blast-radius-guard),
which otherwise refuses an omission it cannot explain. The field is optional
and needs no capability.

### When a report is not an inventory

`ObservedStateReport.manifestStatus` suspends those full-list semantics. An
agent's durable manifest is its only memory of what it is running, so an agent
that cannot read it sends empty lists because the host's contents are
*unknown*, not because it is idle. A report carrying `inventoryComplete: false`
says so explicitly: the control plane records the condition and the resource
snapshot and applies none of the workload half. The agent also advertises zero
capacity and converges nothing while it cannot see its host.

Non-nil with `inventoryComplete: true` is the milder partial case: some
manifest entries cannot be routed by the build running on the host (an
unrecognized `hypervisorType` after an agent rollback). Those workloads are
still reported as present, so the lists remain an inventory. See
[agent](./agent.md).

### Omission is not teardown

A short desired list is not always intent: a database restored from backup, an
agent re-enrolled under a new record, or a project-delete cascade racing a
create all produce one. So teardown takes an explicit round trip:

1. The agent **holds** anything it has that a sync doesn't list — running,
   untouched, adopted into no generation — and reports it in
   `ObservedStateReport.unrecognized` (kind, id, the generation it last
   applied, and its observed status).
2. The control plane decides once per workload and remembers the verdict
   (`agent_workload_claims`). A record that still exists means the *sync* is
   wrong, so teardown is refused and logged loudly, permanently. Only "no
   record at all" authorizes one.
3. Authorized teardowns come back as `DesiredStateMessage.tombstones`
   (`DesiredWorkloadTombstone`: kind, id, generation). The agent honors a
   tombstone exactly as it honors an `.absent` desired entry, under the same
   staleness guard — the generation is minted above whatever the agent
   reported applying.

`ObservedStateReport.teardownRefusal` carries the agent-side blast-radius
guard's refusal (see [agent](./agent.md)); the control plane records it on the
agent row and surfaces it in the UI.

## Shared DTOs

The rest of the package is vocabulary used on both sides:

- **`VMSpec`** (`VMSpec.swift`) — the hypervisor-neutral machine description:
  CPU/memory/disk sizing, `BootSource` (`.disk(firmware:)` vs
  `.directKernel(kernel:initramfs:cmdline:)`), the `MachineProfile`
  (`secureBoot`/`tpm`; nil decodes to `.default`, both off), `cpuType`
  (`VMCPUType`: `host`, a portable level, or a QEMU model; without it an agent
  leaves an existing VM's CPU alone), `VolumeSpec`, `NetworkSpec` with an address per family,
  `ConsoleSpec`, SSH keys, create-time `metadataSource` (`iso`/`imds`; a stored
  manifest without it decodes as `iso`), and verbatim caller-supplied cloud-init
  `userData`. `CloudInitUserDataFormat` (`CloudInitUserData.swift`) is the
  shared header-detection table: the control plane validates that user data
  starts with a header cloud-init dispatches on, and the agent labels the
  payload's MIME part with the matching content type.
- **`GuestCertificateAssignment`** (`guest_certificate` on `DesiredVMState` and
  `DesiredSandboxState`) — present while this host should hold an X.509
  certificate for the guest: its SPIFFE ID and the placement generation to quote
  in `POST /agent/{vms,sandboxes}/{id}/x509-svid`. Absent means that it must not
  hold one, whatever the reason. No key or certificate crosses the sync. Turning
  certificates on or off moves no generation. See
  [guest identity](./guest-identity.md#certificates).
- **`InstanceMetadata`** (`InstanceMetadata.swift`) — what a VM's link-local
  metadata service tells the guest about itself: instance/project ids,
  hostname, environment, `region`/`availabilityZone` placement keys,
  `MetadataNIC` entries (device name, MAC, network, address + prefix per
  family, gateway, MTU, DNS), SSH keys, `userData`/`vendorData`, tags (the
  VM's annotations, never its labels), and an optional `IdentityPolicy`. It rides `DesiredVMState` so metadata is mutable
  and converges like everything else.
  - Treat it as a **publication boundary**: any process in the guest that can
    reach the link-local address reads every field. Placement detail is carried
    unconditionally; the renderer decides whether a project's guests are told
    where they run.
  - `noCloudSeedToken` is a credential the agent uses to authenticate only an
    IMDS-backed VM's NoCloud bootstrap URL. It is not rendered as a document
    and must not be logged.
  - `IdentityPolicy` carries the VM's SPIFFE ID
    (`spiffe://<trust-domain>/vm/<vm-id>`), the audiences the metadata service
    may mint JWT-SVIDs for, and an optional TTL bound. No key or token crosses
    the sync; the agent mints through the placement-checked
    `POST /agent/vms/{vmID}/jwt-svid`.
  - Only `instanceId`/`projectId` are required. A missing required key inside
    `metadata` fails the whole `DesiredStateMessage` and stops that agent
    converging on everything.
  - `serviceEnabled` is not published — it decides whether the rest is served.
    It lives on the document so policy and payload cannot drift and so
    `MetadataStore`'s durable restore brings both back after a restart. A live
    payload must carry it explicitly; absence does not enable the service.
  - `userData`/`vendorData` are carried **inline**, so the agent serves exactly
    what the last sync said with no fetch that can fail afterwards. The bound
    is the 16 MiB frame. The sync also carries the 64 KiB-capped
    `VMSpec.userData` per VM for the seed ISO, so the worst case is ~128 KiB per
    VM, or roughly 130 VMs per host all at the user-data cap. If that needs
    raising, the lever is an IMDS-specific limit below
    `CloudInitUserDataFormat.maxBytes`, not a second transport.
- **`HypervisorType`** (`HypervisorTypes.swift`) — `qemu` / `firecracker` /
  `apple_virtualization`, the driver-registry key. `HypervisorSupport`
  describes what each agent probed at registration (acceleration, pause,
  snapshots, direct kernel boot, limits).
- **`VMStatus`** (`VMModels.swift`) — observed status, plus `isTransitional`.
  Its JSON codec maps unknown strings to `.unknown`; binary validation rejects
  unspecified and unrecognized tags.
- **Sandbox types** (`SandboxModels.swift`) — `SandboxSpec`, `SandboxStatus`
  (adds `.exited`/`.stopped`), `RegistryCredential`.
- **Images** — `ArtifactKind` (`disk-image`/`kernel`/`initramfs`/`rootfs`),
  `ImageInfo`/`ArtifactInfo`, and `OCIImageReference` (parse/normalize OCI
  references, Docker Hub normalization).
- **Addressing** (`IPAddressing.swift`) — the project's own IPv4/IPv6 value
  types with CIDR math (containment, overlap, RFC 5952 canonicalization,
  EUI-64/ULA derivation), since Foundation has no portable IP types.
- **Host/platform** — `CPUArchitecture`, `OperatingSystem` (raw values match
  release-asset naming), `HostInfo`.
- **`AgentResources.memoryAccounting`** — physical, host-reserved,
  workload-effective, remaining allocatable, and QEMU allowance bytes.
  Remaining bytes are already net of host reserve and backend overhead.

## Managed VM guest configuration

`DesiredVMState.guestConfig: GuestConfig?` extends the VM's desired state. It
uses **the enclosing VM generation**: every accepted edit bumps that
generation, and consumers ignore stale generations before any guest write.
There is no second generation counter, command language, or transport.

A missing `guestConfig` means no managed guest intent. A present object
requires all four arrays:

```json
{
  "packages": [{"name": "curl", "state": "present"}],
  "files": [{"path": "/etc/example.conf", "content": "hello\n", "mode": "0644"}],
  "services": [{"name": "example.service", "enabled": true}],
  "sysctls": [{"key": "net.ipv4.ip_forward", "value": "1"}]
}
```

- **Packages**: `present` or `absent` only. No version pinning, repository
  configuration, scripts, or package-manager flags.
- **Services**: boot enablement only, with no implied start, stop, or restart.
- **Files**: regular UTF-8 text writes with explicit permission bits. `mode` is
  four octal digits starting with zero (no special bits). No append, remote
  source, templating, deletion, owner, or group.
- **Sysctls**: nonempty single-line values. Guest support and persistence are
  realization concerns.

**Omission withdraws management, never reverses changes.** Removing an entry,
sending empty arrays, or setting `guestConfig` to nil does not remove packages,
delete files, disable services, or reset sysctls. Package removal and service
disablement require explicit `absent` and `enabled: false` entries. List order
expresses no dependencies or execution sequence.

`GuestConfig.validate()` is the reusable API boundary validator; encoding and
decoding also validate. Unknown object fields and enum values fail closed.
Validation errors do not echo caller values.

| Limit | Value |
|---|---|
| Entries per section | 128, identities unique within a section |
| Names | at most 255 ASCII bytes, beginning with a letter or digit |
| Package names | additionally allow `.+_:-` |
| Service names | additionally allow `._-@:` |
| Sysctl keys | additionally allow `._-`; nonempty dot-separated components |
| File paths | canonical absolute non-root, up to 4096 UTF-8 bytes; no empty, dot, or parent components or control characters |
| File content | no NUL; 65,536 UTF-8 bytes per file, 262,144 per configuration |
| Sysctl values | at most 1024 UTF-8 bytes; no control characters except tab |

These limits are per VM; the assembler must still respect the whole-sync frame
budget. Rules for the guest writer:

- Refuse unsafe traversal and nonregular destinations in the guest, never on
  the host. The schema does not resolve symlinks.
- Use argument arrays, not interpolated shell commands.
- Do not log configurations, file content, sysctl values, or command output.
  Observation errors identify a field or item index and a fixed failure
  category.

### Guest realization observations

`ObservedVMState.guestConfigObservation` is optional and generation-scoped. It
contains `generation`, `status` (`converged` / `failed`), nullable `error`, and
bounded arrays: packages (`name`, nullable `version`), files (`path`, nullable
`sha256` / `mode`), services (`name`, nullable `enabled` / `activeState`), and
sysctls (`key`, nullable `value`). No file contents or command output are
reported. Success requires complete identities and no error. Failure may
contain partial facts and also sets the VM's `lastError` / `failedGeneration`.

Item-level failures are explicit: optional `failedItem` contains `section`
(`packages`, `files`, `services`, or `sysctls`), `identity` (package/service
name, file path, or sysctl key), and a fixed `reason` matching the top-level
`error`. It names the failed observation/apply/read-back row; other unmet rows
were not necessarily attempted. Journal, validation, or interrupted-pass errors
have no failed item. Failed-item identity and reason survive restart in the
metadata journal.

### Guest control channel

The host talks to the VM guest daemon over guest-control protocol v4, which is
versioned independently of the workload protocol.

- Requests: `converge_guest_config` (`generation`, `guest_config`) and
  `guest_config_state` (`nonce`, `observation`). Sandbox init does not realize
  VM guest intent.
- The daemon advertises `capabilities: ["guest_config_convergence"]` in its
  `pong`. The host requires that capability before sending the request; a guest
  that does not advertise it receives no intent until it is upgraded.
- First-boot installation is pinned to guest release v0.1.3
  (`GuestAgentBootstrap.defaultRelease`). Existing VMs are never automatically
  updated.
- The host performs the ping handshake on the same connection, and every reply
  is checked against that boot nonce.
- Guest-control lines are bounded at 1 MiB. Only `converge_guest_config`
  requests and their response line use a 4 MiB bound, derived from worst-case
  JSON escaping of the field limits above.

### Terminal retry fence

`ObservedVMState.guestConfigFailedGeneration` attributes a terminal failure to
`convergeGuestConfig`, including loss of the channel before read-back. Host
resize, networking, boot, and edge failures carry no guest failure attribution;
the control plane preserves their host diagnostic and does not invent a guest
operation outcome. Dependency waits remain retryable and do not stamp this
field.

The persisted verdict returns as `DesiredVMState.guestConfigFailedGeneration`.
A restarted agent may adopt the VM and perform preceding host steps, but refuses
the guest step at that generation before invoking its transport. Only a newer
VM generation permits another attempt.

## Update-only bridge

`GET /agent/update/v1` is a separate frozen, SVID-authenticated contract for
bridge-capable binaries. It carries only the control plane's protocol major and
an already authorized update artifact. It does not register a workload session
and is not a workload compatibility adapter. See
[staging and bootstrap limits](./agent-updates.md#stable-bridge-exchange).

## Tests

`shared/Tests/StratoSharedTests/` (swift-testing) doubles as usage
documentation: `MessageEnvelopeTests.swift`, `ReconciliationProtocolTests.swift`,
`WireProtocolTests.swift`, `AgentProtocolCompatibilityTests.swift`, and
`GuestExecMessageTests.swift` show the expected encode/decode flows and
compatibility behavior.
