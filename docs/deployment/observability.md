# Observability: Metrics & Traces

The control plane emits OpenTelemetry **metrics** and **traces** (and logs) over
OTLP. Metrics started with the failure modes the 2026-06-12 end-to-end test made
painful to diagnose — agents silently going away, heartbeats drying up, VMs
landing in `.error` — and have since grown to cover the request path and the
core control-loop subsystems. Traces give a per-request span tree so a slow or
failing API call can be followed through authorization, scheduling, and the
agent sync it triggers.

This page is the catalog of those signals and the alert runbook built on them.

## Enabling metrics & traces

Metrics flow through the swift-metrics facade and traces through the
swift-distributed-tracing facade, both backed by the OTLP exporter when
OpenTelemetry is bootstrapped. Controlled by environment variables (see
`configure.swift`):

| Variable | Default | Notes |
|----------|---------|-------|
| `OTEL_METRICS_ENABLED` | `true` | Master switch for metric export |
| `OTEL_TRACES_ENABLED` | `true` | Master switch for trace/span export |
| `OTEL_LOGS_ENABLED` | `true` | Adds OTLP log export; console/stdout logging always remains enabled |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `localhost:4317` | Where to ship OTLP |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `grpc` | `grpc` or `http/protobuf`. Over HTTP the exporter adds `/v1/metrics` and so on to the endpoint |
| `OTEL_METRIC_EXPORT_INTERVAL` | `60000` | Milliseconds between two metric exports |
| `OTEL_SERVICE_NAME` | `strato-control-plane` | `service.name` resource attribute |
| `OTEL_RESOURCE_ATTRIBUTES` | — | Extra resource attributes; merged over the built-in `service.version` / `service.instance.id` / `deployment.environment.name` |

The Compose deployment stores metrics in its own Prometheus without further
setup, next to the host metrics from the agents. Logs and traces are off there:
the manifest sets both to `false`. See [Metrics in the Compose
deployment](#metrics-in-the-compose-deployment).

When metrics or traces are disabled, their facade uses a no-op backend —
emission call sites (`Counter`/`Gauge`/`Timer`, `withSpan`) stay in the code but
cost nothing. Disabling OTLP logs leaves the console backend in place. The OTel
backends are skipped entirely under the `.testing` environment.

Production should run with `OTEL_METRICS_ENABLED=true` pointed at a collector.
The Helm chart wires this via the `opentelemetry.*` values.

## Metrics in the Compose deployment

The control plane and the DNS exporter send OTLP over HTTP to port 4318 of
`proxy`, which passes it on to the Prometheus receiver. Neither port is
published. Prometheus keeps 15 days.

Prometheus has no published port because it has no authentication. To look at
it, put this in `docker-compose.override.yml` beside the manifest, run
`docker compose up -d`, and open `http://localhost:9090` on the host or through
an SSH tunnel:

```yaml
services:
  prometheus:
    ports:
      - "127.0.0.1:9090:9090"
```

To send the metrics to a collector of your own instead, set
`OTEL_EXPORTER_OTLP_ENDPOINT` in `.env` to an address that the control-plane
container can reach. A collector that speaks gRPC, usually on port 4317, also
needs `OTEL_EXPORTER_OTLP_PROTOCOL=grpc`. The bundled Prometheus then has no
control plane metrics, and its alerts have nothing to work with.
`OTEL_METRICS_ENABLED=false` turns the export off.

::: warning Upgrading a deployment that already uses a collector
Compose used to send OTLP over gRPC. If your `.env` sets
`OTEL_EXPORTER_OTLP_ENDPOINT` to a gRPC collector, add
`OTEL_EXPORTER_OTLP_PROTOCOL=grpc` before you update.
:::

## Alerts

Strato ships the alerts of the [runbook](#alert-runbook) below as Prometheus
rules, in one file for every deployment:
[`deploy/compose/prometheus/strato.rules.yml`](https://github.com/samcat116/strato/blob/main/deploy/compose/prometheus/strato.rules.yml).
`severity` is `warning` or `critical`, and the `runbook` annotation names the
section to read.

| Deployment | Who evaluates the rules | How alerts reach you |
|---|---|---|
| Compose | The bundled Prometheus | Name an Alertmanager in `deploy/compose/prometheus/alertmanagers.yml` |
| Helm, bundled Prometheus | The bundled Prometheus | `opentelemetry.prometheus.alertmanagers` |
| Helm, Prometheus Operator | Your Prometheus, with `opentelemetry.prometheusExport.prometheusRule.enabled: true` | Your operator's Alertmanager |

::: warning Nobody is notified until there is an Alertmanager
Strato doesn't include one. Without it, alerts only show on the `/alerts` page of
Prometheus.
:::

`alertmanagers.yml` is a Prometheus [file service
discovery](https://prometheus.io/docs/prometheus/latest/configuration/configuration/#file_sd_config)
list, which Prometheus rereads when it changes. Updates leave it alone:

```yaml
- targets: ["alertmanager.example.com:9093"]
```

The rules assume one Strato deployment per Prometheus. In one that stores several,
a healthy deployment can hide the outage of another, so give each its own.

## Scraping the chart from an existing Prometheus

The control plane has **no `/metrics` endpoint of its own** — it pushes OTLP to
a collector. What a Prometheus scrapes is the collector's `prometheus` exporter
(port `8889`), which re-exposes everything in the metric catalog below.

That exporter is controlled by `opentelemetry.prometheusExport`, which is
independent of `opentelemetry.prometheus` (the chart's *bundled* Prometheus
StatefulSet). To scrape strato from a monitoring stack you already run, without
also standing up a second Prometheus and its PVC:

```yaml
opentelemetry:
  enabled: true

  prometheusExport:
    enabled: true          # default: exposes the scrape endpoints
    serviceMonitor:
      enabled: true        # needs the monitoring.coreos.com CRDs
      labels:
        release: kube-prometheus-stack   # match your operator's serviceMonitorSelector
    prometheusRule:
      enabled: true        # Strato's alerts, see above
      labels:
        release: kube-prometheus-stack   # match your operator's ruleSelector

  prometheus:
    enabled: false         # no bundled Prometheus, no 10Gi PVC
    # Keeps the Workload Identity "Issuance" panel working without it
    url: "http://kube-prometheus-stack-prometheus.monitoring.svc:9090"
```

This renders three ServiceMonitors:

| Target | Port | What it carries |
|--------|------|-----------------|
| `<release>-otel-collector` | `prometheus` (8889) | Strato application metrics (the catalog below) |
| `<release>-otel-collector` | `metrics` (8888) | The collector's own pipeline health — set `serviceMonitor.collectorTelemetry: false` to drop it |
| `<release>-spire-server` | `metrics` (9988) | SPIRE SVID-signing counters, one target per replica |
| `<release>-envoy` | `metrics` (9902) | Envoy sidecar metrics, one target per replica — see [below](#envoy-and-post-quantum-key-exchange) |

Without the Prometheus Operator, set `prometheusExport.podAnnotations: true`
instead for `prometheus.io/scrape` annotation discovery (plain Prometheus
`kubernetes_sd`, Grafana Alloy, DataDog).

Logs and traces stay on the OTLP path; only metrics need the scrape endpoint.
For traces, see [Sending traces to a backend](#sending-traces-to-a-backend)
below.

Setting `opentelemetry.prometheusExport.enabled: false` **and**
`opentelemetry.prometheus.enabled: false` removes the exporter, its Service and
container ports, and the SPIRE and Envoy metrics listeners entirely.

::: warning networkPolicy
With `networkPolicy.enabled: true`, an external `opentelemetry.prometheus.url`
on a non-443 port needs its own rule in `networkPolicy.egress` — the chart can
only scope the built-in rule to its own Prometheus pods.
:::

## Envoy and post-quantum key exchange

The Envoy sidecar that terminates agent mTLS serves its metrics at
`GET :9902/stats/prometheus`, and the bundled Prometheus in both the Compose
stack and the chart scrapes it. The port exposes nothing else from Envoy's admin
interface.

`envoy_listener_ssl_curves` counts handshakes by key exchange. An agent
connection should be `X25519MLKEM768`; anything else is an agent, or a proxy in
between, that can only do a classical exchange. It still connects, so nothing
else will tell you:

```text
sum by (envoy_ssl_curve) (increase(envoy_listener_ssl_curves[1d]))   # all
increase(envoy_listener_ssl_curves{envoy_ssl_curve!="X25519MLKEM768"}[1h]) > 0   # alert
```

The counter moves only on a new connection, and an agent holds its WebSocket
open. Look over a day or more, or restart the agent. Grafana Alloy also connects
here to deliver node telemetry and is counted with the agents.

## Sending traces to a backend

Spans reach the chart's collector over OTLP, but by default the collector's
traces pipeline ends in the `debug` exporter: it receives every span, logs a
one-line summary per batch, and drops them. **Enabling `traces` alone does not
store a trace anywhere.** Give the pipeline a real destination:

```yaml
opentelemetry:
  traces:
    enabled: true
    exporter:
      otlp:
        # host:port, no scheme. gRPC, matching what the control plane speaks.
        endpoint: tempo.monitoring.svc.cluster.local:4317
        insecure: true      # plaintext; fine for a same-cluster backend
```

Anything that speaks OTLP works — Tempo, Jaeger (`:4317` with its OTLP receiver
enabled), or an upstream collector that fans out further.

Agents send their spans to a receiver that you name on each host, see
[Agent traces](agents.md#agent-traces). Point both at the same backend, or each
trace ends where the host's work begins.

| Value | Default | Notes |
|-------|---------|-------|
| `traces.exporter.otlp.endpoint` | `""` | `host:port`. Empty leaves the pipeline on `debug` |
| `traces.exporter.otlp.insecure` | `true` | Plaintext gRPC. Set `false` for TLS |
| `traces.exporter.otlp.caFile` | `""` | PEM CA bundle path, mounted separately. Only read when `insecure: false` |
| `traces.exporter.otlp.headers` | `{}` | Per-export headers — a tenant ID (`X-Scope-OrgID`) or API token |

Setting an endpoint also **removes** `debug` from the traces pipeline, so the
collector stops narrating every batch into its own stdout — which your log
shipper would otherwise pay to store.

::: warning networkPolicy
`networkPolicy.egress` allows port 4317 already, but that rule is for the
control plane reaching the collector. A collector shipping to a backend on some
other port (or off-cluster) needs its own rule.
:::

## Metric catalog

Almost all metrics of the control plane are defined in one place:
`control-plane/Sources/App/Telemetry/Telemetry.swift`. Emission goes through the
swift-metrics facade, so every call site is a no-op unless `OTEL_METRICS_ENABLED`
is on. Agents send [metrics of their own](#agent-work) by another route.

In Prometheus, `job` is the service name and `instance` is one control plane
process, with a new value at every start. A timer is a histogram in seconds,
with `_bucket`, `_sum` and `_count` series. Every replica exports its own series.
Use `sum` for counters. Use `max` for gauges that describe the database or an
agent, since several replicas may export the same fact.

### Request layer (RED)

Emitted once per HTTP request by `MetricsMiddleware`, so the whole API surface is
covered without per-route instrumentation. `route` is the matched **route
pattern** (`/api/vms/:vmID`), never the concrete path, so cardinality stays
bounded; unmatched requests fall back to `unmatched`.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_http_server_requests_total` | counter | `method`, `route`, `status` = `2xx`…`5xx` | Request count by route and status class |
| `strato_http_server_request_duration_seconds` | timer | `method`, `route` | Request latency distribution |

### PostgreSQL advisory locks

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_advisory_lock_acquisitions_total` | counter | `namespace` | Successful transaction- and session-lock acquisitions |
| `strato_advisory_lock_wait_duration_seconds` | timer | `namespace` | Time from the first attempt until successful acquisition; graph its upper percentiles to find cross-replica contention |
| `strato_advisory_lock_release_failures_total` | counter | `namespace` | A session lock could not be confirmed released. **Alert on any increase** and inspect the paired critical log for the resource UUID and digest |
| `strato_advisory_lock_slow_waits_total` | counter | `namespace` | Waits of a second or more for a transaction lock, including those that failed. A warning is logged for each |
| `strato_database_transaction_aborts_total` | counter | `sqlstate_class` = `40`, `55`, `23`, …, `outcome` = `retry` \| `exhausted` | PostgreSQL aborted a transaction that may be retried (`40001`, `40P01`, `55P03`, or a named unique race). `exhausted`: the last attempt failed too, and the caller got an error |

`namespace` is deliberately the only metric label. Resource UUIDs and digests
belong in logs and diagnostic queries, not an unbounded metric dimension. The
stable `classid` mapping in PostgreSQL's two-`int4` advisory-lock space is:

| `classid` | Namespace | `classid` | Namespace |
|-----------|-----------|-----------|-----------|
| 1 | `schema_migration` | 7 | `floating_ip_pool` |
| 2 | `user_registration` | 8 | `resolver_index` |
| 3 | `project_network` | 9 | `dns_zone` |
| 4 | `sandbox_snapshot_lineage` | 10 | `volume_attachment` |
| 5 | `quota` | 11 | `security_group_membership` |
| 6 | `ipam` | 12 | `agent_enrollment` |
| 13 | `floating_ip_site_admission` | 14 | `vm_placement` |
| 15 | `folder_tree` | 16 | `dns_export` |
| 17 | `agent_placement` | 0 | `agent_inventory` |

List held and waiting Strato locks with signed digests that match the
application's logs:

```sql
SELECT pid,
       classid::bigint AS namespace,
       CASE WHEN objid::bigint > 2147483647
            THEN objid::bigint - 4294967296
            ELSE objid::bigint
       END AS object_digest,
       mode,
       granted
FROM pg_locks
WHERE locktype = 'advisory'
  AND objsubid = 2
  AND classid::bigint BETWEEN 0 AND 17
ORDER BY granted, namespace, object_digest;
```

Object keys hash the UUID's 16 binary bytes with SHA-256, take the first four
bytes in network order, and reinterpret that value as a signed `int4`.
Singleton locks use digest `0`. To compare a candidate UUID with `objid`:

```sql
WITH candidate(id) AS (VALUES ('00112233-4455-6677-8899-aabbccddeeff'::uuid)),
hashed AS (
  SELECT id,
         (get_byte(sha256(uuid_send(id)), 0)::bigint << 24)
       | (get_byte(sha256(uuid_send(id)), 1)::bigint << 16)
       | (get_byte(sha256(uuid_send(id)), 2)::bigint << 8)
       |  get_byte(sha256(uuid_send(id)), 3)::bigint AS unsigned_digest
  FROM candidate
)
SELECT id,
       CASE WHEN unsigned_digest > 2147483647
            THEN unsigned_digest - 4294967296
            ELSE unsigned_digest
       END AS object_digest
FROM hashed;
```

### Agent lifecycle & VM health

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_agent_connections_total` | counter | — | Agent successfully (re)registered |
| `strato_agent_disconnections_total` | counter | `reason` = `connection_closed` \| `unregister` \| `stale` | Agent connection ended |
| `strato_agent_registration_failures_total` | counter | `reason` = `register_error` \| `unsupported_protocol` \| `organization_scope_mismatch` \| `missing_organization_scope` \| `same_named_networks_unsupported` | A registration attempt was rejected |
| `strato_agent_send_failures_total` | counter | `kind` = `message` \| `success` \| `error` | Failed to encode/send a message to an agent over its WebSocket |
| `strato_agent_up` | gauge | `agent` = agent name | `1` while online, `0` while not. Every replica reads it from the database each ~30s, so a restarted control plane still reports an agent that was already down. Absent for an agent that never connected, was deregistered, or was forced offline by an operator. Two agents with one name in different trust domains share a series, which is `0` if either is down. The basis for the "agent down" alert |
| `strato_agent_manifest_unreadable` | gauge | `agent` = agent name | `1` while the agent can't read its own list of workloads. It then offers no capacity and applies no changes. **Alert on `> 0`** |
| `strato_agent_observed_inventory_refused` | gauge | `agent` = agent name | `1` while the control plane refuses the agent's report because it lacks too many of the workloads placed there. **Alert on `> 0`** |
| `strato_agent_dependency_available` | gauge | `agent`, `dependency` = `libvirt`, … | Whether a service that the agent needs on its host allows new work. `0` while the agent is offline |
| `strato_agent_dependency_consecutive_failures` | gauge | `agent`, `dependency` | Failed checks of that service in a row |
| `strato_agent_dependency_remediation_count` | gauge | `agent`, `dependency` | How often the agent tried to repair it |
| `strato_agent_dependency_restart_count` | gauge | `agent`, `dependency` | How often it was restarted |
| `strato_agent_heartbeat_staleness_seconds` | gauge | `agent` = agent name | Seconds since the agent's last heartbeat, recorded each ~30s cycle **while connected**. Secondary "heartbeats slowing" signal; stops updating once the agent is swept |
| `control_plane_clock_offset_seconds` | gauge | — | Signed PostgreSQL-minus-replica wall-clock offset, emitted by every replica each maintenance tick. Warn beyond an absolute value of 1 second; destructive sweeps are fenced beyond 30 seconds |
| `strato_volume_io_configured_limit_total` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Sum of configured per-volume ceilings on the agent. Compare with the applied total; a mismatch means desired policy is not in force |
| `strato_volume_io_applied_limit_total` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Sum of ceilings the agent read back from libvirt |
| `strato_volume_io_observed_rate_total` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Sum of live rates calculated from consecutive libvirt block-stat samples |
| `strato_volume_io_configured_volumes` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Number of placed volumes configured with a ceiling in this dimension |
| `strato_volume_io_applied_volumes` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Number of placed volumes whose libvirt readback contains a ceiling in this dimension |
| `strato_volume_io_observed_at_ceiling_volumes` | gauge | `agent`, `dimension` = `iops` \| `bytes_per_second` | Number of volumes currently at or above 90% of the applied ceiling |
| `strato_vm_errors_total` | counter | `reason` = `reconciliation` \| `convergence_failed` \| `stuck_convergence` \| `mutation_failed` | A VM transitioned into `.error` |
| `strato_sandbox_errors_total` | counter | `reason`, the same four | A sandbox transitioned into `.error` |
| `strato_vm_drift_total` | counter | — | A VM's observed state changed out-of-band with no mutation in flight (issue #260) |
| `strato_load_balancer_unauthorized_observations_total` | counter | — | Load-balancer observations rejected because the reporting agent does not author the logical network. Debug logs identify the reporter and resource; investigate stale or misconfigured controllers |
| `strato_desired_state_assembly_failures_total` | counter | `kind` = `vm`, `reason` = `boot_volume_count` \| `non_canonical_boot_volume` \| `terminating_boot_volume` \| `missing_volume_identity` \| `invalid_volume_device_name` \| `unexpected` | One workload entry could not be assembled and was omitted while the rest of the host payload continued. Alert on any increase; inspect the named VM in the paired error log and its degraded condition |
| `strato_desired_state_write_conflicts_total` | counter | `resource_kind`, `writer` | A background task found that a newer change had overtaken it, and dropped its own write. Normal in small numbers |
| `strato_diverged_workloads` | gauge | `kind` = `vm` \| `sandbox` | Current workloads whose acknowledged observed status has remained different from desired state for at least 15 minutes with no mutation outstanding. Recorded every sweep, including zero. **Alert on `> 0`** |
| `strato_secrets_encryption_unopenable` | gauge | `table` = one of the four recoverable-secret columns | Stored secrets the boot keyring could not open. Recorded for every table at startup, including zero. **Alert on `> 0`**; `/health/ready` also reports `secrets-encryption` degraded. |

### Host pressure and workload contention

Agents sample Linux pressure and contention every **15 seconds**. The sampler
runs in its own detached utility task and writes a last-completed in-memory
snapshot. The 20-second heartbeat and observed-state loops only read that
cache; they never perform procfs, sysfs, cgroup, QMP, or guest I/O. A slow or
failed read can therefore make a signal unavailable, but cannot delay
heartbeat liveness or desired-state reconciliation.

Host data comes from `/proc/pressure/{cpu,memory,io}`, `/proc/meminfo`,
`/proc/vmstat`, zram `mm_stat`, and the MGLRU control file. Workload data comes
from cgroup v2 `memory.current`, `memory.events`, the three pressure files, and
`cpu.stat`. Libvirt QEMU cgroups are resolved from the domain PID's unified
cgroup membership. Jailed Firecracker sandboxes use their dedicated jailer
cgroup. An unjailed Firecracker workload does not have an attributable process
boundary, so the agent reports its cgroup signals as unavailable instead of
mislabeling the agent cgroup as workload data.

Every remotely read scalar has a companion
`*_resource_signal_available{signal=...}` gauge. `1` means the raw gauge is a
measurement, including a legitimate zero; `0` means the kernel, backend, guest
source, or latest read did not provide it, and the raw gauge is removed. PSI
`some` and `full` lines are independently available. Guest steal time follows
the same contract and remains unavailable until a guest metrics source supplies
it. QEMU balloon total, available, and actual bytes retain their existing
guest/QMP source and are exported alongside the cgroup signals.

Host metrics carry only a control-plane-issued `agent_id`. Workload metrics
add the control-plane-issued `workload_id` and bounded `kind` (`vm` or
`sandbox`). The remaining labels (`resource`, `stall`, `event`, and `signal`)
are closed vocabularies. Tenant names, projects, tags, errors, paths, and guest
values never become labels. Cardinality is therefore a fixed number of series
per live agent plus a fixed number per live workload; finalization explicitly
removes a workload's UUID series.

| Metric family | Type | Labels | Meaning |
|---------------|------|--------|---------|
| `strato_agent_resource_health` | gauge | `agent_id` | `0` unknown, `1` healthy, `2` pressured, `3` critical |
| `strato_agent_pressure_average10_percent` | gauge | `agent_id`, `resource`, `stall` | Host CPU, memory, or I/O PSI 10-second stall percentage |
| `strato_agent_pressure_total_seconds` | gauge | `agent_id`, `resource`, `stall` | Host cumulative PSI stall time |
| `strato_agent_{swap_total,swap_used,zswap_stored,zswap_pool,zram_used,zram_original}_bytes` | gauge | `agent_id` | Host swap and compressed-memory gauges. `zram_original` is the size before compression |
| `strato_agent_{major_faults,reclaim_scanned_pages,reclaim_reclaimed_pages,swap_in_pages,swap_out_pages,oom_kills}_total` | gauge | `agent_id` | Host kernel counters; exported as gauges because a host restart resets them |
| `strato_agent_{swap_in_pages,swap_out_pages}_per_second` | gauge | `agent_id` | Current swap rates |
| `strato_agent_memory_{physical,host_reserved,workload_effective,remaining_allocatable}_bytes` | gauge | `agent_id` | The host's memory, what is kept for the host itself, what workloads take, and what can still be given out |
| `strato_agent_memory_compression_ratio` | gauge | `agent_id`, `tier` = `zswap` \| `zram` | Original size divided by compressed size |
| `strato_agent_memory_warning` | gauge | `agent_id`, `warning` = `swap_thrashing` \| `oom_kill` | `1` while the agent warns about this |
| `strato_agent_memory_profile_enabled` | gauge | `agent_id` | Whether the agent manages the host's memory profile |
| `strato_agent_memory_profile_healthy` | gauge | `agent_id` | `0` if the profile could not be applied as configured. Absent without a profile |
| `strato_agent_memory_profile_{configured_tier,effective_tier}` | gauge | `agent_id`, `tier` | `1` on the tier that is configured, or in effect |
| `strato_{agent,workload}_resource_signal_available` | gauge | the labels of the raw gauge, `signal` | Whether the raw gauge is a measurement, see above |
| `strato_agent_mglru_enabled` | gauge | `agent_id` | `1` enabled, `0` exposed but disabled; check availability to distinguish unsupported |
| `strato_workload_resource_health` | gauge | `agent_id`, `workload_id`, `kind` | Same bounded health summary for one workload cgroup |
| `strato_workload_pressure_average10_percent` | gauge | `agent_id`, `workload_id`, `kind`, `resource`, `stall` | Per-workload cgroup PSI |
| `strato_workload_pressure_total_seconds` | gauge | `agent_id`, `workload_id`, `kind`, `resource`, `stall` | Per-workload cumulative PSI stall time |
| `strato_workload_memory_current_bytes` | gauge | `agent_id`, `workload_id`, `kind` | Current cgroup memory charge |
| `strato_workload_memory_events_total` | gauge | `agent_id`, `workload_id`, `kind`, `event` | `low`, `high`, `max`, `oom`, `oom_kill`, and `oom_group_kill` counters |
| `strato_workload_cpu_usage_seconds_total` | gauge | `agent_id`, `workload_id`, `kind` | Cumulative cgroup CPU use |
| `strato_workload_cpu_throttled_seconds_total` | gauge | `agent_id`, `workload_id`, `kind` | Cumulative cgroup CPU throttling time |
| `strato_workload_cpu_throttled_periods_total` | gauge | `agent_id`, `workload_id`, `kind` | Cgroup periods in which CPU was throttled |
| `strato_workload_guest_steal_seconds_total` | gauge | `agent_id`, `workload_id`, `kind` | Guest-reported cumulative steal time, when a guest source exists |
| `strato_workload_balloon_{total,available,actual}_bytes` | gauge | `agent_id`, `workload_id`, `kind` | Preserved virtio-balloon guest statistics and QMP actual size |

The raw PSI values are the alert authority. The health gauge is a compact
operator and future-placement field derived from `avg10`: `pressured` starts at
CPU `some` 10%, memory `some` 5% or `full` 0.5%, and I/O `some` 10% or `full`
1%; `critical` starts at CPU `some` 50%, memory `some` 20% or `full` 2%, and I/O
`some` 30% or `full` 5%. Agent, VM, and sandbox detail responses also expose
the full availability-bearing snapshot plus a control-plane receipt timestamp;
freshness decisions must use that receipt time, not the agent's wall clock.

### Guest identity

`guest` is `vm` or `sandbox`. No label names a guest or a SPIFFE ID: for those, use
the logs and the [audit trail](/deployment/audit-logging#guest-identity).

The control plane's own view, summed across replicas (the bundle sequence with
`max`):

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_guest_certificates_total` | counter | `guest`, `outcome` = `issued` or the reason for a refusal: `not_placed_here` \| `stale_placement` \| `not_running` \| `issuance_disabled` \| `identity_revoked` \| `organization_mismatch` \| `guest_not_found` \| `unknown_agent` \| `invalid_request` \| `rate_limited` \| `signer_unavailable` \| `no_client_certificate` \| `unauthenticated` | A host's request for a guest's certificate was answered |
| `strato_guest_certificate_duration_seconds` | timer | `guest`, `outcome` | How long the answer took, with the key service's part |
| `strato_guest_signer_requests_total` | counter | `organization_id`, `operation` = `prepare` \| `sign`, `result` = `ok` \| `no_signer` \| `trust_domain_mismatch` \| `key_service_refused` \| `key_service_error` \| `key_service_unreachable` \| `internal_error` | An organization's signer was used, or prepared because someone turned certificates on |
| `strato_guest_signer_request_duration_seconds` | timer | `operation`, `result` | The same, without the organization |
| `strato_guest_trust_bundle_sequence` | gauge | `organization_id` | The revision of the organization's roots. It rises if the key service had to make a new signer |
| `strato_guest_identity_mints_total` | counter | `outcome` | A guest JWT-SVID was minted or refused |

What each host reports in its heartbeat. Agents have no metrics endpoint, so the
control plane exports these for them. A host that has had no guest with certificates
since its agent started reports nothing, and a host's series end when it disconnects
or sends no heartbeat for a minute.
Totals are gauges that start over with the agent.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_agent_guest_identities` | gauge | `agent_id`, `guest`, `state` = `ready` \| `expiring` \| `issuing` \| `refused` | Guests that should have a certificate. `expiring`: it has less than a third of its lifetime left, which a working renewal never lets happen. `issuing` and `refused` have none. **Alert on `expiring` and `issuing`** |
| `strato_agent_guest_certificates_failing` | gauge | `agent_id`, `guest` | Guests whose last request failed. Each tries again after 1 second, then twice as long each time up to 5 minutes |
| `strato_agent_guest_certificate_longest_failure_seconds` | gauge | `agent_id`, `guest` | How long the first of those has been failing |
| `strato_agent_guest_certificate_requests_total` | gauge | `agent_id`, `guest`, `operation` = `issue` \| `renew`, `outcome` = `issued` \| `refused` \| `unavailable` \| `unreachable` \| `rejected` | Requests as the host saw them end. `unavailable`: the control plane answered that it can't now. `unreachable`: no answer. `rejected`: the answer was not a usable certificate for the guest |
| `strato_agent_guest_certificate_request_seconds_total` | gauge | `agent_id`, `guest`, `operation` | Time spent on those requests. Divide its increase by the increase in requests for the average |
| `strato_agent_guest_trust_bundle_age_seconds` | gauge | `agent_id`, `guest` | Time since the guest that has waited longest was given its trust bundle. Every renewal brings the current one |
| `strato_agent_guest_trust_bundles_outdated` | gauge | `agent_id`, `guest` | Guests with an older bundle than another guest of the same organization on this host |
| `strato_agent_guest_identity_channels` | gauge | `agent_id`, `guest`, `state` = `connected` \| `incompatible` \| `missing` | Whether the host can reach the part inside the guest that serves the certificate. A VM without the identity daemon is `missing` for as long as its certificates are on |
| `strato_agent_guest_identity_streams` | gauge | `agent_id`, `guest` | Open Workload API calls of programs in the guests |
| `strato_agent_guest_identity_undelivered_total` | gauge | `agent_id`, `guest` | Certificates withheld from a sandbox because the host could not record the delivery first |

### Teardown safety & site networking

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_site_network_controller_up` | gauge | `site` | `1` while the site's designated network controller can author its topology, `0` while it is offline or unable to, or while a site with overlay-capable hosts has none (issue #833). Read from the database like `strato_agent_up`. Absent for a site without overlay networking. **Alert on `== 0`** — the highest-value alert in this area: one node going quiet stalls *every* new networked workload in its site, and this fires before an operator sees the first refusal |
| `strato_fleet_state_read_timestamp_seconds` | gauge | — | When this replica last read `strato_agent_up` and `strato_site_network_controller_up` from the database, by the database's clock. A replica that loses the database keeps exporting its last values, so the alerts pass over one where this has not changed for 10 minutes |
| `strato_workload_tombstones_total` | counter | `kind` | A workload an agent holds was confirmed to have no control-plane row, so its teardown was authorized by tombstone. Expected near zero — ordinary deletes keep their rows until the agent confirms absence |
| `strato_workload_teardowns_withheld_total` | counter | `reason` = `row_present_here` \| `row_on_other_agent` | An agent reported holding a workload a sync omitted while the row still exists, so teardown was refused. **Alert on it firing at all**: it means the control plane described a host incorrectly (before STR-98 the same condition destroyed the workloads instead of counting them) |
| `strato_workload_claims_held` | gauge | `agent`, `reason` | Level-triggered companion to the counter above: how many workloads an agent currently holds that the control plane refused to tear down, recorded on every report including zero. Alert on `> 0` — the counter only fires at the transition, so it goes silent across a control-plane restart while the condition persists |
| `strato_agent_teardown_refusals_total` | counter | — | An agent refused a sync's teardowns because its blast-radius guard tripped |

### Agent auto-update rollout (issue #434)

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_agent_auto_update_assignments_total` | counter | — | The rollout sweep assigned an agent its target version |
| `strato_agent_auto_update_converged_total` | counter | — | An assigned agent re-registered at its target version |
| `strato_agent_auto_update_failures_total` | counter | `reason` = `agent_reported` \| `health_budget` | An assigned update failed terminally, halting the rollout |
| `strato_agent_auto_update_parked_total` | counter | — | An assigned agent stayed blocked past the health budget and was parked |

### Control loop (scheduler, reconciliation)

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_scheduler_placements_total` | counter | `strategy`, `outcome` = `success` \| `no_candidate` \| `error` | A placement decision resolved |
| `strato_scheduler_placement_duration_seconds` | timer | `strategy` | Placement selection latency |
| `strato_mutation_duration_seconds` | timer | `kind` = `vm` \| `sandbox` \| `volume` \| …, `mutation` = `create` \| `boot` \| `delete` \| …, `outcome` = `succeeded` \| `failed` | From an accepted request to its verdict, as the user waits for it. A delete is only counted once the resource is gone, never as `failed`. A guest configuration change on a stopped or paused VM waits for the next boot and is not counted. For a VM or sandbox that is asked to run, `create` is the time from request to running. Buckets reach from 0.25 seconds to 30 minutes |
| `strato_agent_poll_total` | counter | `mode` = `conditional` \| `unconditional`, `outcome` = `served` \| `not_modified` \| `assembly_budget_exhausted` \| `park_refused` | A desired-state poll resolved. `served` is a full `200` payload; the other outcomes are conditional polls that finish with `304` |
| `strato_agent_desired_state_last_full_refetch_timestamp_seconds` | gauge | `agent` = agent name | Unix timestamp of the last full `200` payload served for a request without `If-None-Match`. Conditional requests and failed response assembly do not update it |
| `strato_dns_export_last_success_timestamp_seconds` | gauge | — | Emitted by the `App dns-export` process, not the control plane. Unix timestamp of its last successful answer from the control plane, changed or not. The exporter asks again within about a minute, so alert when it is more than 5 minutes old: outside DNS clients are being answered from old zone files |
| `strato_dns_inbound_zones` | gauge | — | DNS zones that are on for outside clients. While it is above 0, a DNS exporter has to be running |

### Agent work

What an agent measures about its own work. The names are in
`agent/Sources/StratoAgentCore/AgentTelemetry.swift`. Agents send these through
the Grafana Alloy that the installer sets up on each host, so they arrive like
the host metrics do, not through `OTEL_EXPORTER_OTLP_ENDPOINT`. An agent without
Alloy sends none. See [Agent metrics](agents.md#agent-metrics).

`agent` is the agent's name, as in the control plane's metrics, `job` is
`strato-agent` and `instance` is the agent's ID.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_agent_reconcile_duration_seconds` | timer | `kind`, `outcome` | One attempt to bring a workload to the state it should be in, all steps together |
| `strato_agent_reconcile_step_duration_seconds` | timer | `kind`, `step` = `create` \| `boot` \| `delete` \| …, `outcome` | One step of such an attempt |
| `strato_agent_reconcile_queue_duration_seconds` | timer | `kind` | How long an attempt waited for earlier work on the same workload |
| `strato_agent_reconcile_items` | gauge | `kind`, `state` = `queued` \| `running` \| `waiting` \| `failing` | Workloads with work left on this host. `waiting` ones need something else first, such as a volume. `failing` ones failed the last time, and also count as `queued` or `running` during a retry |
| `strato_agent_backend_call_duration_seconds` | timer | `backend` = `libvirt` \| `firecracker` \| `network`, `operation`, `outcome` = `ok` \| `refused` \| `timeout` \| `cancelled` \| `error` | One call to libvirt, to a microVM's Firecracker API, or to OVN and Open vSwitch through the agent's network service |
| `strato_agent_image_fetch_duration_seconds` | timer | `source` = `control_plane` \| `registry`, `outcome` as above | Fetching an image that was not in the host's cache. `registry` includes unpacking a sandbox image into a disk |
| `strato_agent_image_downloaded_bytes_total` | counter | `source` | Bytes that those downloads brought in |

`kind` is `vm`, `sandbox`, `volume`, `volume_snapshot`, `vm_checkpoint` or
`sandbox_snapshot`. The `outcome` of an attempt or step is `ok`, `transient` (the
agent retries), `permanent` (it doesn't until something changes), `blocked` (a
condition on the host has to change first), `waiting` (for another component) or
`interrupted` (the agent was stopping, so nothing was recorded about the
workload). Neither `waiting`, `interrupted` nor a backend's `refused` is a
fault: a call that asks about a VM that isn't there gets `refused`.

Three useful queries:

```text
# Share of failed attempts per host and kind
sum by (agent, kind) (rate(strato_agent_reconcile_duration_seconds_count{outcome=~"transient|permanent|blocked"}[15m]))
  / sum by (agent, kind) (rate(strato_agent_reconcile_duration_seconds_count[15m]))

# Slowest 5% of libvirt calls, per operation
histogram_quantile(0.95, sum by (le, operation) (
  rate(strato_agent_backend_call_duration_seconds_bucket{backend="libvirt"}[15m])))

# From request to running for sandboxes, median
histogram_quantile(0.5, sum by (le) (
  rate(strato_mutation_duration_seconds_bucket{kind="sandbox", mutation="create", outcome="succeeded"}[1h])))
```

### Coordination store

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_coordination_store_unavailable` | gauge | — | `1` after a failed call to Valkey, `0` after the next one that works. Replica-local. **Alert on `> 0`** for some minutes |
| `strato_coordination_fail_open_total` | counter | `operation` | A coordination call failed or was skipped, and the control plane went on without it |

### Image storage

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_image_object_deletions_pending` | gauge | — | Stored image files that are to be deleted |
| `strato_image_object_deletions_failing` | gauge | — | Those that failed at least once. If it stays above zero, the image store refuses deletes and fills up |
| `strato_image_import_recoveries_total` | counter | `outcome` = `resumed` \| `abandoned` | An image import whose worker went away was continued, or given up after too many interruptions |

### Workload logs

What the control plane does with VM and sandbox logs on their way to Loki.
Replica-local. `kind` says whose logs.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_workload_log_queue_depth` | gauge | `kind` | Messages waiting |
| `strato_workload_log_queue_bytes` | gauge | `kind` | Their size |
| `strato_workload_log_batch_duration_seconds` | timer | `kind` | How long a batch took |
| `strato_workload_log_push_failures_total` | counter | `kind` | Loki didn't accept a batch |
| `strato_workload_log_dropped_total` | counter | `kind`, `reason` | Messages lost, for example because Loki was away (`backend_unavailable`, `push_failed`) or because the agent doesn't own the workload (`unowned`) |

### Interactive sessions (console and exec)

Replica-local; sum across replicas for a fleet view.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_interactive_sessions` | gauge | — | Attached serial-console, graphics-console, and exec sessions on this replica. Ceiling: 1,024 |
| `strato_interactive_output_queued_bytes` | gauge | — | Browser output handed to WebSockets and not yet written; updated on every write and completion. Ceiling: 256 MiB per replica, 4 MiB or 1,024 frames per session |
| `strato_interactive_session_refusals_total` | counter | `kind` = `serial_console` \| `graphics_console` \| `exec`, `reason` = `session_limit` | A new session was refused because the replica was at its session ceiling. The browser gets close code 1013 (try again later) |
| `strato_interactive_output_aborts_total` | counter | `kind`, `reason` = `session_budget` \| `replica_budget` \| `write_failed` | A session was closed because its browser stopped reading or its socket failed. The agent stream is closed with it |
| `strato_sandbox_streams` | gauge | — | Connections into sandboxes open on this replica, such as forwarded ports. Ceiling: 1,024 |
| `strato_sandbox_stream_refusals_total` | counter | `limit` = `replica` \| `agent` \| `sandbox` | A connection was refused because the replica (1,024), the agent (256) or the sandbox (128) was at its ceiling |

### Webhook delivery

The queue gauges are database snapshots. Every control-plane replica observes
the same durable outbox, so aggregate them with `max` across replicas, **never
`sum`**. The per-subscription gauge is emitted for every live subscription,
including zero, so a recovered queue does not leave a stale nonzero series.
Deleting a subscription unregisters its UUID-labelled gauge.

The counters are different: only the replica that performed the work
increments them. Sum their rates or increases across replicas. For example:

```text
max(strato_webhook_delivery_pending)
max(strato_webhook_delivery_oldest_pending_age_seconds)
max(strato_webhook_delivery_dropped)
max(strato_webhook_delivery_last_dropped_timestamp_seconds)
max by (subscription_id) (strato_webhook_delivery_subscription_pending)
sum(rate(strato_webhook_delivery_attempts_total[5m]))
sum by (result) (rate(strato_webhook_delivery_results_total[5m]))
```

Scope these queries to one deployment when a metrics backend contains several
clusters.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_webhook_delivery_pending` | gauge | — | Total pending delivery rows in PostgreSQL, including scheduled retries and active claims |
| `strato_webhook_delivery_oldest_pending_age_seconds` | gauge | — | Age of the oldest pending row; records zero when the queue is empty. This is the primary delivery-latency alert signal |
| `strato_webhook_delivery_subscription_pending` | gauge | `subscription_id` | Pending rows for each subscription, including an explicit zero |
| `strato_webhook_delivery_attempts_total` | counter | — | HTTP delivery attempts started. Its summed rate measures endpoint work, not terminal queue drain: retryable failures remain pending |
| `strato_webhook_delivery_results_total` | counter | `result` = `succeeded` \| `failed` \| `dead` | Durable claimed-row verdicts. `failed` remains pending; `dead` includes exhausted attempts and rows parked because their subscription is disabled |
| `strato_webhook_delivery_dropped` | gauge | — | Committed `dropped` rows still present in the seven-day delivery history. It can fall when history is pruned or a row is manually redelivered |
| `strato_webhook_delivery_last_dropped_timestamp_seconds` | gauge | — | When the newest `dropped` row in the delivery history was dropped, or 0 without one. Alert on this and not on the count, which also falls when old rows are pruned |

### Audit and IAM decision-log completeness

Both security-record streams retry transient delivery failures off the request
path. A batch gets eight attempts with bounded exponential backoff. Audit
delivery tracks retries per destination, so a database write that succeeded is
not repeated merely because Loki or a webhook failed. IAM decisions use the
same retry policy for their database batch.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_security_records_lost_total` | counter | `stream` = `audit` \| `iam_decision`; `cause` = `queue_count_limit` \| `queue_byte_limit` \| `record_too_large` \| `delivery_failure` \| `incomplete_shutdown`; `destination` = `all` \| `database` \| `log` \| `loki` \| `webhook` | Records dropped from a configured destination after queue shedding or exhausted retries, plus records whose delivery could not be confirmed before shutdown. `destination=all` means the record never entered delivery or its final destination is unknown. |

Alert on any increase:

```text
sum by (stream, cause, destination) (
  increase(strato_security_records_lost_total[5m])
) > 0
```

This counter makes known gaps loud; the in-memory queues still cannot report a
replica that is killed before it can emit the metric. Eliminating that crash
window requires a durable transactional outbox.

### Authorization (Cedar)

Every `IAMAuthorizer.authorize` funnels through the same instrumented entry, so
this is the allow/deny rate and evaluation latency for the entire API.

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_authz_decisions_total` | counter | `decision` = `allow` \| `deny` | A Cedar decision was evaluated (503/500 faults are not counted) |
| `strato_authz_evaluation_duration_seconds` | timer | — | Entity-slice load + policy-set evaluation latency |

### IPAM

| Metric | Type | Labels | Meaning |
|--------|------|--------|---------|
| `strato_ipam_allocations_total` | counter | `family` = `ipv4` \| `ipv6` | A NIC address was allocated from a network's subnet |
| `strato_ipam_allocation_failures_total` | counter | `family`, `reason` = `pool_exhausted` \| `invalid_subnet` \| `invalid_gateway` | An allocation failed; `pool_exhausted` is the capacity signal |
| `strato_network_interface_duplicate_mac_addresses` | gauge | — | Canonical MAC addresses assigned to more than one VM or sandbox NIC at startup; zero is healthy |

### Notes on the labels

- **`strato_agent_disconnections_total{reason}`** — `connection_closed` is the
  WebSocket close handler, `unregister` is a graceful agent shutdown, `stale` is
  the heartbeat monitor sweeping an agent that went quiet for >60s.
- **`strato_vm_errors_total{reason}`** and **`strato_sandbox_errors_total{reason}`** —
  `reconciliation`: a VM or sandbox that should be on a host is missing from that host's report. `convergence_failed`: the agent
  reported that it could not carry out a change, such as a failed create or boot.
  `stuck_convergence`: a change passed its deadline without an answer.
  `mutation_failed`: the control plane itself could not complete the change.

## Distributed tracing

Traces are enabled with `OTEL_TRACES_ENABLED` (default `true`) and export over
the same OTLP endpoint as metrics. Every signal is stamped with the
`service.version`, `service.instance.id` (the coordination replica ID),
`deployment.environment.name`, and (when built with one) `vcs.revision` resource
attributes, so a trace can be tied back to the exact build and replica that
produced it.

Note that enabling the pillar only gets spans as far as the collector — see
[Sending traces to a backend](#sending-traces-to-a-backend) for storing them.

### Coverage

- **Per-request server span** — `TracingMiddleware` opens one span per HTTP
  request with HTTP semantic-convention attributes (`http.request.method`,
  `http.route`, `http.response.status_code`, …), named by the matched route. It
  also extracts inbound W3C `traceparent`, so a client or gateway trace continues
  through the control plane, and publishes the span on `request.serviceContext`
  so everything below nests under it.
- **`iam.authorize`** — one child span per Cedar decision, with `iam.action`,
  `iam.resource_type`, `iam.principal`, and `iam.decision`.
- **`scheduler.select_agent`** — one span per placement, with `scheduler.strategy`,
  `scheduler.candidate_count`, `scheduler.selected_agent`, and (on failure)
  `scheduler.outcome`.
- **Desired-state polls** — `GET /agent/desired-state` is covered by the normal
  per-request server span, including its database assembly work.
- **`converge <kind> <mutation>`**, such as `converge vm boot` — from an accepted
  request to its verdict, in the trace of that request, with `strato.workload.id`
  and `strato.outcome`. The same wait that `strato_mutation_duration_seconds`
  times. It ends long after the request's server span, which covers only the time
  until the `202`.
- **The agent's work** on a request — see [Into the agent](#into-the-agent).
- **Background work** — one root span per round of the agent maintenance loop,
  webhook and SSF delivery, audit, IAM and session upkeep, and per message that an
  agent sends (`agent heartbeat`, `agent observed state`, …).
- **`fluent.query`** — one client span per database query, with
  `fluent.query.operation` (`read`/`update`/…), `fluent.query.collection` (the
  table), `fluent.query.namespace`, and a combined `fluent.query.summary`. No
  call site in this repo opens it: FluentKit emits it itself (fluent-kit 1.57.0,
  the version we resolve), so it appears the moment a real tracer is installed.
- **Valkey commands** — likewise emitted by the client library rather than by
  any call site here: valkey-swift opens a client span per command, named after
  the command (`GET`, `SETEX`, `PUBLISH`, …) plus `Pipeline` and `MULTI` for
  batched and transactional execution, with `db.system.name`, `db.operation.name`,
  and `server.address`/`server.port`.
- **Outbound HTTP** — one client span per request through the shared `HTTPClient`
  (OIDC discovery/token/userinfo/JWKS, OCI registry manifests, webhook
  deliveries, audit export), from AsyncHTTPClient's own instrumentation, named
  after the HTTP method and carrying `http.request.method` and
  `http.status_code`.

Spans go through the swift-distributed-tracing facade, which installs a no-op
tracer unless OpenTelemetry bootstraps a real one — so the `withSpan` call sites
cost nothing when tracing is disabled, and are safe under `.testing` (where OTel
is never bootstrapped).

### Into the agent

A `202` answers before any host has done anything. The agent's part joins the
same trace, however much later and through whichever replica it happens:

1. The control plane stores the request's W3C `traceparent` beside the change, in
   its `resource_events` row.
2. The desired state for an agent lists the `traceparent` of each workload whose
   newest request it has not converged yet (`request_traces`). The entry goes away
   once it has. It does not count for the ETag.
3. The agent opens `reconcile <kind>` below that request, with a child span for
   each step (`vm create`), and below those one for each libvirt and Firecracker
   call, each attached or detached network interface and each image fetch.

The trace is stored with the change rather than carried by the Valkey doorbell,
because a doorbell can be lost, wake another replica, or not be needed at all.
Retries of the same request join its trace too. Work that no pending request asked
for, such as correcting drift, is a trace of its own, and so is work for a control
plane that has tracing off.

`reconcile networks`, the pass over all switches, routers and firewall rules that
comes before the workloads, is a trace of its own too: one pass serves every
request that a sync delivers.

An agent records traces only when its own configuration names a receiver, with
[`traces_endpoint`](agents.md#agent-traces). With it, the lines the agent logs
while it works on a request carry `trace_id` and `span_id`, like
[those of the control plane](#correlating-traces-with-logs).

### Bootstrap ordering (why client spans can silently vanish)

`configure(_:)` bootstraps OpenTelemetry **first**, ahead of every client it
configures. This is load-bearing, not stylistic. Fluent resolves the tracer per
query, but the Valkey and HTTP clients resolve it once, when their
*configuration value* is constructed:

- `HTTPClient.Configuration.TracingConfiguration.init()` stores
  `InstrumentationSystem.tracer`. Vapor's `app.http.client.configuration` is a
  get-modify-set property, so even reading it to set an unrelated option
  materializes a config that has already captured a tracer.
- `ValkeyTracingConfiguration.tracer` defaults the same way, captured when
  `ValkeyClientConfiguration` is built in `configureValkey`. Both the
  coordination and session clients are built there, for exactly this reason:
  constructing either configuration anywhere earlier — a global, a lazy
  initializer — would leave that client spanless for the process lifetime.

Whatever tracer is installed at that moment is the one those clients use for the
life of the process. Bootstrapping afterwards left both holding the `NoOpTracer`
— both libraries were instrumented and enabled, and neither emitted a single
span. If Valkey or outbound-HTTP spans disappear from the backend while
`fluent.query` and the request spans keep arriving, suspect that something was
constructed ahead of `bootstrapObservability()`.

### Why spans nest: the task-local context, and where it breaks

Every tracer involved — our own `withSpan` call sites, FluentKit, valkey-swift,
async-http-client — finds its parent by reading the task-local
`ServiceContext.current`. Vapor's `TracingMiddleware` binds it when it opens the
server span, and it then flows down the responder chain by task inheritance.

It does not survive a future-based middleware. Vapor 4 still ships several
(`SessionsMiddleware`, `RequestAuthenticator`, `SessionAuthenticator`), and each
chains downstream from inside an `EventLoopFuture` callback:

```swift
return future.flatMap { _ in next.respond(to: request) }
```

That callback runs on the event loop, outside any Swift task, so task-local
storage is gone; the `AsyncMiddleware` bridge below it then starts a fresh
`Task` with nothing to inherit from. Until this was fixed, `ServiceContext`
read back `nil` for the entire remainder of every request — `iam.authorize`, the
rate limiter's Valkey `EVAL`, and every controller's `fluent.query` each opened
a root span in a trace of its own, which is why a dev-cluster sample found 95 of
100 traces containing a `fluent.query` rooted at `fluent.query` itself.

`ServiceContextRestoringMiddleware` closes it: `request.serviceContext` lives on
the `Request` object and is untouched by the event-loop hop, so re-binding the
task-local from it restores parenting for everything below. It is registered
right after the session authenticator, and **any future-based middleware added
after that point needs another one behind it**.

This is what the locally-observed orphan `EVAL` turned out to be — an `EVAL`
issued **inside** a `GET /api/vms` landing in its own trace. Nothing about
valkey-swift's connection pool was involved: it resolves the parent from
`ServiceContext.current` like everything else, and there was no parent to find.

Fluent's `transaction` breaks it the same way: it runs its closure in a task
started from the event loop. The control plane declares a `transaction` of its own
on `Database`, in `Telemetry/TraceContext.swift`, that carries the context over.
It hides FluentKit's inside the `App` module, so call sites need nothing special.

Timer-driven work and messages from an agent have no request to attach to. They
run in `withBackgroundSpan`, which starts a trace per round. Use it for a new
background loop. Without it, each of the loop's database queries and Valkey
commands is a trace by itself.

### Correlating traces with logs

`ControlPlaneMain.swift` bootstraps SwiftLog once with the console handler, the
optional OTLP handler, and swift-otel's logging metadata provider. Any line
logged inside a span therefore carries `trace_id`, `span_id` and `trace_flags`
in both sinks. The default console handler renders metadata as a sorted,
bracketed suffix:

```
[ INFO ] http_request [http.route: /api/vms, method: GET, path: /api/vms, span_id: 5f3a…, trace_flags: 1, trace_id: 9c1e…]
```

That is what makes a log line addressable from its trace. In Grafana, a Loki
derived field extracting `trace_id: ([0-9a-f]+)` links each line to the trace in
Tempo, and Tempo's `tracesToLogsV2` links the other way.

The provider costs nothing when there is no active span: it reads
`ServiceContext.current` and returns no metadata, which covers every line logged
before OTel bootstraps and every deployment running with tracing off.

### Not yet traced

A desired-state poll and the doorbell that woke it are not linked to the request
that caused them. One poll can deliver many changes, so it is a trace of its own.
The [agent's work](#into-the-agent) is linked to the request directly.

The guest sides (the sandbox guest and the VM identity daemon) make no spans.

## Alert runbook

Every condition here ships as a [Prometheus rule](#alerts). Thresholds are
starting points; tune to your fleet size and SLOs.

### No metrics from the control plane

- **Alert:** `StratoMetricsMissing`. No `control_plane_clock_offset_seconds` has
  arrived for 10 minutes, and that lasted 5 more. Every replica always exports
  this one.
- **Severity:** critical. No other alert here can fire in the meantime.
- **First checks:** is a control plane running, and is `OTEL_METRICS_ENABLED` on?
  Then follow the path. In Compose: the control plane's log for `Failed to export
  metrics`, then `docker compose ps proxy prometheus`. In Kubernetes: the
  collector's log.

### Host CPU contention is violating the density budget

- **Alerts:** `StratoHostCPUPressure`, `StratoHostCPUPressureCritical`.
- **Condition:** alert on CPU PSI, not load average. The warning is 10% of the
  last 5 minutes stalled, for 5 minutes:

  ```promql
  max by (agent_id) (
    rate(strato_agent_pressure_total_seconds{resource="cpu",stall="some"}[5m])
  ) >= 0.10
  ```

  This uses the cumulative stall time and not
  `strato_agent_pressure_average10_percent`, because a host that goes away leaves
  its last average behind but stops adding stall time. A host without the signal
  has no series.

  Page at 50%, or earlier when workload CPU-throttled time rises and the
  affected workload's latency SLO is burning.
- **First checks:** compare host CPU PSI with per-workload CPU PSI and the rate
  of `strato_workload_cpu_throttled_seconds_total`. A high load average without
  CPU PSI is not this alert: runnable demand that the CPUs are serving is not
  evidence of contention by itself.

### Host memory reclaim is approaching an OOM

- **Alerts:** `StratoHostMemoryPressure`, `StratoHostMemoryPressureCritical`,
  `StratoHostOOMKill`, `StratoWorkloadOOM`.
- **Condition:** warn when memory PSI `some` exceeds 5% or `full` exceeds 0.5% of
  the last 5 minutes, for 5 minutes. Page at 20%/2%, on any increase in
  `strato_agent_oom_kills_total`, or when
  `strato_workload_memory_events_total{event="oom"}` rises.
- **First checks:** graph host memory PSI with the rates of major faults,
  reclaim scanned/reclaimed pages, swap/zswap/zram use, per-workload
  `memory.current`, and `memory.events`. For QEMU VMs, compare balloon total,
  available, and actual bytes. Pressure and reclaim should move before an OOM;
  an unavailable companion signal is missing evidence, not a zero.

### Webhook outbox is falling behind

- **Alerts:** `StratoWebhookDeliveryBehind`, `StratoWebhookDeliveriesDropped`.
- **Condition:** alert when
  `max(strato_webhook_delivery_oldest_pending_age_seconds)` exceeds the webhook
  delivery SLO for 5 minutes. Five minutes is a useful initial warning
  threshold; unlike `WEBHOOK_DELIVERY_INTERVAL_SECONDS`, it measures actual
  queued delay under load. Also alert for an hour after
  `max(strato_webhook_delivery_last_dropped_timestamp_seconds)`: committed
  delivery history shows that the queue reached its fixed safety ceiling and
  intentionally shed rows. `strato_webhook_delivery_dropped` counts them for the
  seven days that the history covers.
- **Severity:** warning when age exceeds the SLO or a drop occurs. Page if age
  and total depth keep rising for 15 minutes, or drops continue across several
  windows.
- **First checks:** compare
  `max(strato_webhook_delivery_pending)` with
  `max by (subscription_id) (strato_webhook_delivery_subscription_pending)` to
  distinguish a broad backlog from one hot subscription. Then compare the
  summed attempt rate with
  `sum by (result) (rate(strato_webhook_delivery_results_total[5m]))`.
  Rising `failed` results point to endpoint health, DNS/SSRF rejection, or
  request timeouts; those rows may be waiting in backoff for as long as one
  hour. A deep pending gauge also includes future retries and active leases, so
  a low immediate attempt rate does not by itself prove a capacity problem.
  Confirm delivery is enabled, inspect worker errors, the `next_attempt_at` and
  `claimed_until` distribution, and result rates over the full backoff window.
  Then scale control-plane replicas if due, unleased work for healthy endpoints
  still cannot keep up. Lowering the 15-second interval does not increase
  busy-drain throughput; it changes the no-work and sweep-error retry delay.

### Agent disconnected too long

- **Alerts:** `StratoAgentDown`, `StratoAgentDownLong`.
- **Condition:** `strato:agent_up:max == 0` for 5 minutes. The `agent` label names
  the down node. The rules file computes this as the `max` of `strato_agent_up`
  over the replicas that read the database in the last 10 minutes, because one that
  lost it would go on saying `1`. The `max` matters after a control plane
  restart, when the old process's series lingers for 5 minutes. Use this gauge, **not** `strato_agent_heartbeat_staleness_seconds`:
  the staleness gauge stops updating once the 60s stale sweep removes the agent
  from memory, so it never climbs to a 5-minute threshold. `strato_agent_up` keeps
  reporting `0` after the sweep, so the alert actually fires.
- **Severity:** warning at 5 min, page at 15 min (capacity loss / VMs unmanaged).
- **If the host is gone for good:** force it offline or deregister it, which also
  ends the alert.
- **First checks:** is the agent process alive on the node? Network path to the
  control plane? Look at `strato_agent_registration_failures_total` (an agent
  stuck in a reconnect loop that keeps being rejected shows rising
  registration failures with the `reason` naming why).

### Site network controller is down

- **Alert:** `StratoSiteNetworkControllerDown`.
- **Condition:** `strato:site_network_controller_up:max == 0` for 5 minutes. It is
  computed like `strato:agent_up:max` above.
- **Severity:** critical. No network change in the site takes effect, and new
  workloads with networking wait. What is already running keeps its network.
- **First checks:** open the site and look at its network controller. If that
  agent is offline, bring it back. If it is online, its OVN isn't working: see
  `strato_agent_dependency_available` for it. If it won't be back soon, designate
  another OVN-capable agent. A site without a controller needs one too.

### Guest certificates are failing

- **Alerts:** `StratoGuestCertificatesFailing`, `StratoGuestCertificatesRefused`,
  `StratoGuestSignerFailing`.
- **Condition:** guests that should have a certificate have none, or will soon:

  ```promql
  sum by (agent_id, guest) (
    strato_agent_guest_identities{state=~"expiring|issuing"}
  ) > 0
  ```

  for 5 minutes. A working renewal starts long before a certificate counts as
  `expiring`, and a new guest is `issuing` for seconds. Alert on
  `state="refused"` separately: the control plane decided that, so it is a
  question about policy and not an outage.
- **Severity:** warning. Page if it covers several hosts, since a sandbox
  certificate lives 15 minutes and a VM's an hour.
- **First checks:** find out how far it reaches.

  | What you see | What is broken | Then |
  |---|---|---|
  | `strato_guest_signer_requests_total` with a `result` other than `ok` for **every** organization | The key service, for everyone. `key_service_unreachable`: it is down or the network is. `key_service_error`: it is sealed or broken. `key_service_refused`: the control plane's secret is wrong. `no_signer`: this control plane has no `KEY_SERVICE_ADDRESS` | [When the key service is down](/deployment/key-service#when-it-is-down) |
  | The same for **one** `organization_id`, with others `ok` | That organization's signer. `no_signer`: it was never made, or the organization was deleted. `key_service_error`: the key service has lost it | Turn certificates on again for one of its guests, which makes the signer again |
  | Signers are `ok`, and **one** `agent_id` has guests `issuing` or `expiring` with `strato_agent_guest_certificate_requests_total{outcome="unreachable"}` rising | That host can't reach the control plane | The agent's log, `Could not obtain a guest certificate` |
  | Certificates are `ready` on a host, but `strato_agent_guest_identity_channels{state="missing"}` or `{state="incompatible"}` isn't 0 | Delivery into the guest: the identity daemon isn't running in the VM, or the guest is too old | `guestIdentityObservation` of the VM; the agent's log for a sandbox |
  | `strato_agent_guest_identity_undelivered_total` rising | The host can't record what it hands to sandboxes, so it hands them nothing | Disk space and errors where the agent keeps its sandboxes |
  | `strato_agent_guest_identities{state="refused"}` is above 0 and nothing else is wrong | Policy, for those guests | `strato_guest_certificates_total` by `outcome` for the reason, then the audit events `identity.guest_svid_refused` for the guest |
  | `strato_guest_certificates_total{outcome="unauthenticated"}` rising | A host can't sign in: it was forced offline or deregistered, or its SPIRE agent has no valid certificate. Such a host may be disconnected and then has no `strato_agent_*` series | Whether that was intended, then the host's [enrollment](/deployment/agents) |
  | No refusals and no failures, but guests of one organization refuse **each other**, and its `strato_guest_trust_bundle_sequence` rose | Its signer was replaced (audit event `identity.guest_signer_replaced`). Guests that have renewed trust only the new root, and the others only the old one | It ends when all have renewed, which takes less than one certificate lifetime. Services outside Strato need the [new bundle](/deployment/key-service#if-the-data-is-lost) |

  To see the signers at a glance:

  ```promql
  sum by (organization_id, result) (
    rate(strato_guest_signer_requests_total{result!="ok"}[10m])
  ) > 0
  ```

### Desired-state full refetch is stale

- **Alert:** `StratoDesiredStateRefetchStale`.
- **Condition:** an online agent has not completed its unconditional
  desired-state correctness backstop for more than **600 seconds** (two default
  300-second intervals):

  ```promql
  (
    time()
    - max by (agent) (
        strato_agent_desired_state_last_full_refetch_timestamp_seconds
      )
  ) > 600
  and on (agent)
  strato:agent_up:max == 1
  ```

  The `max by (agent)` aggregation is intentional: different long polls can be
  served by different control-plane replicas, so the newest exported timestamp
  is authoritative. Gating on `strato_agent_up` suppresses the alert for a node
  that is already known to be disconnected.
- **Threshold:** when an agent overrides
  `desired_state_full_refetch_seconds`, set the threshold to at least twice the
  largest interval used by the agents covered by the rule (or split the rule
  by fleets with different settings).
- **Severity:** warning. Page if it persists past another interval or affects
  multiple online agents.
- **First checks:** compare
  `strato_agent_poll_total{mode="unconditional",outcome="served"}` with
  conditional poll traffic, then inspect the agent's poll/reconnect logs and
  the control plane's `GET /agent/desired-state` errors. Conditional `200`s do
  not prove this backstop is healthy.

### Any VM in `.error`

- **Alert:** `StratoVMErrors`.
- **Condition:** `strato_vm_errors_total` rose in the last 15 minutes. A counter
  appears when it first counts, already at 1, which `increase()` doesn't see. So
  the rule also takes a series that is new. A nonzero count of VMs in `.error` in
  the database is the lasting state.
- **Severity:** warning (operator attention), page if many VMs flip at once
  (likely an agent crash taking its VMs down).
- **First checks:** the `reason` label points at the mechanism. `reconciliation`
  in bulk for one agent ⇒ that agent lost its VMs; cross-reference
  `strato_agent_disconnections_total`. `convergence_failed` ⇒ the VM's
  `conditions` and the agent's log say what went wrong. `stuck_convergence` ⇒ the
  agent never answered: it is offline, or busy with something that hangs.
  `mutation_failed` ⇒ the control plane's log.

### Any sandbox in `.error`

- **Alert:** `StratoSandboxErrors`.
- **Condition:** `strato_sandbox_errors_total` rose in the last 15 minutes, or is
  new, as for VMs above.
- **Severity:** warning, page if many sandboxes flip at once.
- **First checks:** `reason` means the same as for VMs. For `convergence_failed`,
  look at the image first: a registry that refuses the pull, or an image that
  doesn't fit the disk, fails every sandbox made from it.
  `strato_agent_image_fetch_duration_seconds_count{source="registry",outcome="error"}`
  shows which hosts it happens on, and
  `strato_agent_backend_call_duration_seconds_count{backend="firecracker",outcome!="ok"}`
  whether Firecracker refuses the microVM instead.

### Workload remains divergent

- **Alert:** `StratoWorkloadsDiverged`.
- **Condition:** `max by (kind) (strato_diverged_workloads) > 0`. The `kind` label separates
  VMs and sandboxes; the gauge already includes the 15-minute grace window.
- **Severity:** warning for one workload; page when the count rises across many
  workloads or both kinds on one host.
- **First checks:** inspect `conditions.degraded.reason` and
  `conditions.degraded.lastErrorAt` on the workload detail response, then the
  owning agent's warning/error logs. The agent retries transient failures at
  most hourly after its first four attempts; a permanent failure instead logs
  one retry-suppression warning and needs operator repair plus a new generation.

### A workload is left out of its host's desired state

- **Alert:** `StratoDesiredStateAssemblyFailed`.
- **Condition:** `strato_desired_state_assembly_failures_total` rose in the last 15
  minutes.
- **Severity:** warning. The workload keeps running as it was, but changes to it
  don't reach the host.
- **First checks:** the control plane's error log names the workload, and `reason`
  says what is wrong with its volumes.

### A host and the control plane disagree about its workloads

- **Alerts:** `StratoWorkloadClaimsHeld`, `StratoAgentTeardownRefused`,
  `StratoAgentInventoryRefused`, `StratoAgentManifestUnreadable`.
- **Condition:** one side refuses to believe the other about what should run on a
  host. Each of these stops a mistake from destroying workloads, so nothing is
  lost yet. But the host doesn't converge until it is resolved.
- **Severity:** critical.
- **First checks:** which alert it is.

  | Alert | What happened | Look at |
  |---|---|---|
  | `StratoWorkloadClaimsHeld` | The host runs workloads that its desired state lacks, although they exist. `row_present_here`: the control plane left them out. `row_on_other_agent`: they are placed on another agent record | The control plane's log for the agent, and where those workloads are placed |
  | `StratoAgentTeardownRefused` | The host was told to remove more workloads at once than its safety limit allows | Whether that was intended, then the agent's log |
  | `StratoAgentInventoryRefused` | The host reported far fewer workloads than are placed there | Whether they still run on the host. If the loss is real, see `OBSERVED_INVENTORY_ALLOW_BULK_LOSS` in the Compose manifest |
  | `StratoAgentManifestUnreadable` | The agent can't read its own list of workloads | The agent's log, then the disk that holds its state |

- With several replicas, one that an agent has left forgets its values about a
  minute after it last heard from the agent.

### Registration failures spiking

- **Alert:** `StratoAgentRegistrationFailing`.
- **Condition:** more than 3 failures for one `reason` in 10 minutes, counting
  `strato_agent_registration_failures_total` from 0 where its series is new.
- **Severity:** warning. A burst of `organization_scope_mismatch` /
  `missing_organization_scope` means a node's SPIFFE identity doesn't match
  the organization it is enrolled under (an enrollment or trust-domain
  misconfiguration); `unsupported_protocol` is version skew — an agent too
  old or too new for this control plane; a burst of `register_error` points
  at a control-plane/database problem.

### Control plane clock is off

- **Alert:** `StratoClockOffset`.
- **Condition:** `control_plane_clock_offset_seconds` is beyond 1 second, in either
  direction, for 5 minutes.
- **Severity:** warning. Beyond 30 seconds the control plane stops the cleanup
  work that deletes things by age.
- **First checks:** time synchronization on the control plane's host and on the
  database's.

### Coordination store is unavailable

- **Alert:** `StratoCoordinationStoreUnavailable`.
- **Condition:** a replica's calls to Valkey have failed for 5 minutes.
- **Severity:** warning. Work goes on without it, but more slowly. If sessions are
  in the same Valkey, which is the default, nobody can sign in either.
- **First checks:** whether Valkey runs and answers, then its memory. Which calls
  fail: `sum by (operation) (rate(strato_coordination_fail_open_total[5m]))`.

### A database lock was not released

- **Alert:** `StratoAdvisoryLockReleaseFailed`.
- **Condition:** `strato_advisory_lock_release_failures_total` rose in the last 15
  minutes.
- **Severity:** warning. Work on that one resource may wait until the database
  connection closes.
- **First checks:** the control plane's critical log names the resource. The query
  under [PostgreSQL advisory locks](#postgresql-advisory-locks) shows who holds
  the lock.

### Stored secrets cannot be decrypted

- **Alert:** `StratoSecretsUnopenable`.
- **Condition:** `max by (table) (strato_secrets_encryption_unopenable) > 0`.
- **Severity:** critical. What uses those secrets fails, such as sign-in through
  an identity provider.
- **First checks:** the encryption key changed without the old one being kept. Add
  the old key to `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS` and restart. The count
  is taken at startup.

### Audit records were lost

- **Alert:** `StratoSecurityRecordsLost`.
- **Condition:** `strato_security_records_lost_total` rose in the last 15 minutes.
- **Severity:** critical. The audit trail or the IAM decision log has a gap.
- **First checks:** `destination` says where the records didn't arrive, and
  `cause` why. See [Audit and IAM decision-log
  completeness](#audit-and-iam-decision-log-completeness).

### DNS export is stale

- **Alert:** `StratoDNSExportStale`.
- **Condition:** `strato_dns_inbound_zones` is above 0, but no DNS exporter has
  heard from the control plane in the last 5 minutes, or none is running. An
  exporter that sends its metrics elsewhere looks the same.
- **Severity:** warning. Clients outside get answers from old zone files.
- **First checks:** whether `dns-exporter` runs, its log, and whether both sides
  have the same `DNS_EXPORT_TOKEN`. If outside clients no longer need the zones,
  turn them off with `strato dns zone inbound disable`, which ends the alert.

### Readiness probe failing

- **Alert:** `StratoControlPlaneNotReady`.
- **Condition:** `GET /health/ready` returns non-`healthy` (database check down).
  The rule counts what the deployment's own health checks get, and fires when
  more than half of them fail for 2 minutes.
- **Severity:** page — the control plane cannot serve requests reliably.
- **First checks:** database connectivity; the `identity` block in the health
  response confirms *which* instance is failing (see
  [Logging & Log Visibility](/deployment/logging)).

## Verifying locally

`bash deploy/compose/tests/prometheus-rules-test.sh` tests the alert rules, and
that Compose's Prometheus receives what the control plane sends. The rest needs
a running Compose deployment with [Prometheus
reachable](#metrics-in-the-compose-deployment).

For a Linux density host, validate CPU contention with at least two runnable
workers per logical CPU (for example,
`stress-ng --cpu "$(($(nproc) * 2))" --cpu-load 100 --timeout 60s`) while
watching the CPU PSI alert query above. The host
`strato_agent_pressure_average10_percent{resource="cpu",stall="some"}` must
rise; load average is deliberately not part of the rule. Stop the load and
confirm the 10-second PSI average recovers.

Validate memory reclaim in a disposable, bounded cgroup or test workload; do
not run an unbounded allocator on a production agent. Increase its working set
toward `memory.high` while leaving `memory.max` above the target. Before any
OOM, confirm all applicable signals move: host/workload memory PSI, host reclaim
counters, workload `memory.events{event="high"}`, and QEMU balloon available or
actual bytes when the guest supports them. Then lower the working set and
confirm PSI recovers. A kernel/backend without one of these files must instead
emit availability `0` and no raw zero-valued gauge.

- Create a webhook subscription and enqueue an event while delivery is stopped
  → expect `strato_webhook_delivery_pending` and the matching
  `strato_webhook_delivery_subscription_pending` series to rise. Re-enable the
  worker and expect both to return to zero while attempts/results increase.
- Kill an agent → expect `strato_agent_up{agent="…"}` to drop to `0` (and stay
  there) and a `strato_agent_disconnections_total{reason="stale"}` (or
  `connection_closed`) increment. While it's still in the 60s grace window,
  `strato_agent_heartbeat_staleness_seconds` climbs before the sweep removes it.
- With an online agent, query
  `strato_agent_desired_state_last_full_refetch_timestamp_seconds`; it should
  advance only on an unconditional poll roughly every 300 seconds by default.
  `strato_agent_poll_total` should expose `mode="conditional"` and
  `mode="unconditional"` without any ETag or agent-valued counter labels.
- Trigger a VM failure → expect `strato_vm_errors_total` to increment with the
  matching `reason`.
- Start a VM on a host with Alloy → within a minute, expect
  `strato_agent_reconcile_duration_seconds_count{agent="…",kind="vm",outcome="ok"}`
  to rise, and one more `strato_mutation_duration_seconds_count{kind="vm"}`.
