# Inventory and VM deletion under pool pressure

Fluent divides each replica's database budget across event loops, rounding
up to at least two connections per loop. Reports and offline VM deletes
share half of each loop's connections, rounded down. With a budget of 16
and four loops, that permits two operations per loop and eight per replica.
Other consumers can still exhaust the remaining connections.

Only the head of each agent's ordered lane waits for admission. It holds
no database session while waiting. Cancellation removes a queued waiter.
If the grant wins the race, the cancelled caller passes the permit on.

When a report encounters a full pool of permits, it publishes the observed
VM generations in Valkey under its agent and inventory session. A deadline
sweep can defer a matching generation while the report is pending. It never
records success from this hint. The hint expires after five minutes and the
sweep stops deferring five minutes past the deadline even if more hints arrive.
A missing hint or unavailable Valkey leaves normal timeout behavior in effect.
The database session fence and placement checks still govern all writes.

An offline VM DELETE commits a `vm.offline-reap` finalizer with the request.
If the background task stops, the orphan sweep can resume cleanup on its
next pass with a free permit. It skips busy pools without joining the queue.
An absence report can finish the VM delete once its boot volume is gone.
Until then the token survives repeated reports, even when an older replica
refreshes the row timestamp. An online delete waiting for `agent.absent`
cannot enter this path merely because its host later disconnects. Both paths
preserve unknown finalizers and remove the boot volume before the VM.

Each resource transaction forwards desired-state notifications on commit.
The report delivers them after releasing its inventory lock. Offline deletes
deliver after the outer transaction commits. Unconditional polling recovers
lost notifications.

## Regression checks

Run `swift test --package-path control-plane --filter ResourceFinalizerTests`
against disposable PostgreSQL. With the default test fixture's two loops and
two connections per loop, set `DATABASE_POOL_SIZE=4` to admit one operation
per loop. The suite covers queued boot confirmation, interrupted offline
deletion with and without a boot volume, and rollback before notification.
