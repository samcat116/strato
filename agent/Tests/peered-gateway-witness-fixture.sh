#!/usr/bin/env bash
# Synthetic direct L2 witness, never run on a real host. The caller supplies
# a focused Swift test command in a disposable Docker container with NET_ADMIN.
set -euo pipefail
if [[ ! -f /.dockerenv || "${STRATO_TEST_PEERED_ISOLATED_CONTAINER:-}" != 1 || $# -eq 0 ]]; then
  echo "Run only in a disposable, non-host-network Docker container with explicit fixture opt-in" >&2
  exit 1
fi
# A separate veth pair; no physical ports, host network, or external traffic.
controller=strato-wit-a
router=strato-wit-b
if ip link show "$controller" >/dev/null 2>&1 || ip link show "$router" >/dev/null 2>&1; then
  echo "Refusing to reuse an existing interface" >&2
  exit 1
fi
tmp="$(mktemp -d)"
responder=""
created=0
cleanup() {
  if [[ -n "$responder" ]]; then kill "$responder" 2>/dev/null || true; wait "$responder" 2>/dev/null || true; fi
  if [[ "$created" == 1 ]]; then ip link del "$controller" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
ip link add "$controller" type veth peer name "$router"
created=1
ip addr add 192.0.2.10/24 dev "$controller"
ip link set "$controller" up
ip link set "$router" up
# The witness IP is deliberately not assigned to a local interface. An
# independent ARP responder on the far end supplies only matching responses.
python3 - "$router" "$tmp/ready" <<'PY' &
import socket, sys
name, ready = sys.argv[1:]
own = bytes.fromhex(open(f"/sys/class/net/{name}/address").read().strip().replace(":", ""))
source_ip = socket.inet_aton("192.0.2.10")
witness_ip = socket.inet_aton("192.0.2.1")
header = bytes.fromhex("0806000108000604")
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
s.bind((name, 0))
open(ready, "w").close()
while True:
    frame = s.recv(2048)
    if len(frame) < 42 or frame[12:20] != header or frame[20:22] != b"\0\1":
        continue
    if frame[28:32] != source_ip or frame[38:42] != witness_ip:
        continue
    sender = frame[22:28]
    reply = sender + own + header + b"\0\2" + own + witness_ip + sender + source_ip
    s.send(reply)
PY
responder=$!
for _ in {1..100}; do
  [[ -e "$tmp/ready" ]] && break
  kill -0 "$responder" 2>/dev/null
  sleep .02
done
test -e "$tmp/ready"
export STRATO_TEST_PEERED_WITNESS_FIXTURE=1
"$@"
