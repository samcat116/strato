# TCP backend removal (#2244)

Backend DELETE currently accepts no options. The 204 acknowledges the membership
change. Reconciliation happens later and established connections can hang.
A nonempty query or body gets 400 so a requested drain cannot silently become
an immediate deletion. Older servers may ignore options and delete anyway.
Never probe for support by sending DELETE.

[OVN's northbound schema](https://www.ovn.org/support/dist-docs/ovn-nb.5.html)
describes VIP endpoint selection and optional CT flushing on backend changes.
It gives no timed per-backend drain or guarantee of sending a TCP RST to a
client with an established connection. Keep the capability off pending a
verified implementation. A stale monitor or a successful row write cannot
prove that a connection survived.

## Disposable lab only

Use Python 3.11+ on two backend VMs and a client. Keep the VMs up throughout.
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

Check that flows 0 through 11 have replies from both labels across the set.
Each numbered flow keeps its original socket. The new series opens a socket
for each request. Repeat setup if either label is missing. In a second terminal
with the CLI pointed at this disposable project only, record wall times and run

```sh
strato load-balancer get "$LB" -o json
strato load-balancer backend-delete "$LB" "$A_ID"
strato load-balancer get "$LB" -o json
```

Poll GET until active at the changed generation. Record the Northbound VIP
change, Southbound propagation and actual datapath cutover separately.
Compare Unix timestamps in the log (connection start, ping sent, result at)
with the capture. Exclude connects spanning cutover from new-flow verdicts.
Require B to keep answering on every original B socket and all fresh sockets
after cutover. For every original A socket distinguish replies, EOF, reset,
and timeout. Confirm a reset with a client-visible RST in the capture. A broken
pipe, EOF, lost mapping or timeout does not count.

## Remaining acceptance before advertising drain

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
- Repeat for last backend, checked and unchecked pools, inside and floating
  addresses, same and different chassis, and idle and active clients. Use an
  idle TCP client alongside this active probe. Keep UDP behavior unchanged.
