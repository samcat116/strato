# Inventory and VM deletion under pool pressure

Validation plan for [#2344](https://github.com/samcat116/strato/issues/2344).
Run on a disposable Linux lab only. Record both main and candidate SHAs.
These are release checks, not measured results.

## Connection ownership

Fluent divides each replica's DATABASE_POOL_SIZE across its event loops,
rounding up with a minimum of two sessions per loop. Reports and offline VM
deletions share a FIFO per loop, capped at half that loop's sessions rounded
down. At 16 sessions and four loops this admits two per loop, eight per
replica. Multiply the actual rounded pool by the replica count when planning
PostgreSQL capacity. Other consumers can still exhaust the remaining slots.

Only the head of an agent's ordered lane waits for admission. It selects its
database once, waits without a checkout, then checks SQL ownership under the
inventory lock. Cancellation forwards the granted slot. The slot covers the
report including follow-up work, but only the lock body pins a connection.
Resource transactions use that connection. A committed VM reap queues its
agent or DNS scope, including when the boot volume triggers the reap.
Ceph and object storage also queue their hints. The report resolves targets
after unlock. Offline VM deletion drains its hints after the outer commit.
Polling recovers lost hints. No new durable job or replay protocol is involved.

This caps active work. It does not cap retained envelopes behind each lane
(#2265), batch unchanged writes (#2266), or throttle independent sweeps.

## Disposable checks

1. Run the PostgreSQL template-clone harness with
   `swift test --package-path control-plane --filter 'ResourceFinalizerTests|VMOperationTests|VMInstanceIdentityTests'`.
   Check admission, rollback, boot-volume ordering and keyed replay.
2. Repeat [#2328](https://github.com/samcat116/strato/issues/2328) with its
   linked scale-lab revision, one four-CPU replica, pool 16 and 300 simulated
   agents. For each of six fresh cohorts create 100 VMs across 20 networks
   with eight workers and start with 12. Wait for Running. Delete with 16
   workers, refilling on HTTP response without waiting for completion.
   Probe readiness, liveness, agent and VM lists concurrently. Record
   heartbeat gaps, failures and HTTP latency. Sample inventoryWaiterCount,
   per-agent tail backlog, checkout wait and lease duration with lab-only
   instrumentation around admission and withConnection. Sample pg_stat_activity
   by state and transaction age every second. Match requested and completed
   resource_events by VM ID and target generation. Report p95 and p99 per
   trial and every missing or failed terminal event. Require 600 completions
   without recovery and zero pool-related probe or heartbeat errors.
3. For POST /api/vms and DELETE /api/vms/{id}, record the actor, payload,
   Idempotency-Key and resource events. Inject an error after commit before
   the HTTP response and retry identically. Require the same mutation ID,
   generation and resource, one request event and one quota change. Repeat
   with a failure before commit and require no claim or write before retry.
   Check both live and reaped rows. Keyed deletes already store an acceptance
   body. Create still builds detail after commit and replay needs a live VM.
   Also trace unkeyed calls separately without blindly retrying them (#2329).
4. Pause immediately before report doorbell delivery and kill the replica.
   Restart, reconnect the agent and submit the next ordered report. Confirm
   the superseded session cannot write, the terminal event remains unique,
   and host, site controller and DNS converge without the lost hint. Observe
   through an unconditional full fetch (default interval 300 seconds) and
   check for stranded finalizers and outstanding claims. Repeat with a failed
   later resource in the same report to check earlier committed hints survive.
