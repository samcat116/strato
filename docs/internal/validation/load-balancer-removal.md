# TCP backend removal (#2244)

Backend DELETE takes the load balancer and backend IDs. A 204 acknowledges
the membership change. Reconciliation happens later and established connections
can hang. Never send DELETE to discover drain support. The server can ignore
unrecognized options and immediately remove the backend.

[OVN's northbound schema](https://www.ovn.org/support/dist-docs/ovn-nb.5.html)
describes VIP endpoint selection and optional CT flushing on backend changes.
It gives no timed per-backend drain or guarantee of sending a TCP RST to a
client with an established connection. Strato therefore offers cooperative retirement only. A stale monitor or a successful row write cannot
prove that a connection survived.

## Disposable lab only

Use Python 3.11+ on two Linux backend VMs and a client. Keep the VMs up throughout.
Run on A, then repeat on B with its own IP and label B.

```sh
python3 scripts/tests/lb_tcp.py serve "$BACKEND_IP" 8080 --label A
```

Use a TCP listener on port 80 targeting 8080, checks every 2 s, timeout 1 s,
success threshold 1 and failure threshold 2. Wait for both backends online
and the active observed generation to match the desired one. Synchronize clocks.
Start client packet capture in the fixture for the VIP and port and run

```sh
python3 scripts/tests/lb_tcp.py probe "$VIP" 80 --seconds 90 --timeout 8 > flows.jsonl
```

Before deleting anything, confirm all 12 numbered flows are still replying
and the set includes both A and B. Each flow must stay on its own label.
Each numbered flow keeps its original socket. The new series opens a socket
for each request. Restart the probe if setup fails or either label is missing.
The probe logs observations only. A zero exit status alone proves no TCP
property. Allow an outstanding exchange to finish after the sampling window.

In a second terminal
with the CLI pointed at this disposable project only, record wall times and run

```sh
strato load-balancer get "$LB" -o json
strato load-balancer backend-delete "$LB" "$A_ID"
strato load-balancer get "$LB" -o json
```

Poll GET for up to 30 s. Require the generation to advance by one, A to be
absent, and the active observed generation to match. Discard the run on
timeout or a concurrent membership change. Record the Northbound VIP
change, Southbound propagation and actual datapath cutover separately.
Compare Unix timestamps in the log (connection start, ping sent, result at)
with the capture. Exclude connects spanning cutover from new-flow verdicts.
Require B to keep answering on every original B socket and all fresh sockets
after cutover. For every original A socket distinguish replies, EOF, reset,
and timeout. Confirm a reset with a client-visible RST in the capture. A broken
pipe, EOF, lost mapping or timeout does not count.

## Cooperative retirement

Start over with both labels online and 12 active sockets. Record the PID of
the fixture server on A. On A only, run `kill -USR1 "$SERVER_PID"` and wait
for "Listener closed". Leave the process and VM running. In the CLI run

```sh
strato load-balancer backend-retire "$LB" "$A_ID" --grace-seconds 30 --timeout 90
```

Capture the transition to an offline Service_Monitor and the corresponding
Southbound flows. During the 30 s interval, require fresh connections to
reach only B once the new selection takes effect and existing A and B
connections to keep returning their original labels. Allow some A clients
to finish before removal. Check that A stays in the Northbound VIP until
retirement succeeds. Repeat with a timeout shorter than the grace starting
while A is online. Confirm membership persists without further attempts.
Restart the agent mid-window, interrupt evidence beyond its freshness limit,
change a listener, and race a same-IP re-add with an old request in separate
runs. Require new evidence after a gap and rejection of stale generations.
Do not infer a reset or full dataplane convergence from membership alone.

## Remaining acceptance before advertising automatic drain

- Reproduce immediate removal first. Require prompt RST on cut A flows.
  Also add and remove an unrelated backend and require all old flows to survive.
- With a candidate 15 s drain, keep A answering for existing flows while
  excluding new ones. End some A requests normally before expiry (use a shorter
  second probe run). Require RST at expiry only on the remaining A flows.
  Measure from the candidate's documented start and test zero and maximum limits.
- Re-add the same IP with a new backend ID before expiry. Retry the old DELETE,
  race a listener port change, and restart the controller during the window.
  Require the new membership and its flows to survive the old deadline, no
  revival of stale listeners, and unknown health until fresh matching evidence.
- Repeat for last backend (no fresh request may reach A), checked and unchecked
  pools, inside and floating
  addresses, same and different chassis, and idle and active clients. Use an
  idle TCP client alongside this active probe. Keep UDP behavior unchanged.
