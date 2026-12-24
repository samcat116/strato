#!/bin/bash
# VM identity on the kernel's vsock. Needs root, /dev/kvm and vhost_vsock.
#   LAB_BIN    StratoAgentSPIFFETests-test-runner, built with VMIdentityLab.swift
#   LAB_IMAGE  an Ubuntu 24.04 cloud image (never written to)
#   LAB_WORK   an empty directory with 5 GB free; everything the run writes is in it
#   LAB_CID    optional: the VM's context ID
# It uses no libvirt, network, control plane or agent, and stops only what it started.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${LAB_BIN:?}" "${LAB_IMAGE:?}" "${LAB_WORK:?}"
LAB_VM=$(cat /proc/sys/kernel/random/uuid)
export LAB_WORK LAB_VM LAB_CID=${LAB_CID:-2147480100}
fail() { echo "LAB NOT RUN: $*"; exit 2; }

# ---- Look before touching anything.
[ "$(id -u)" = 0 ] || fail "needs root"
[ -e /dev/kvm ] || fail "no /dev/kvm"
[ -d "$LAB_WORK" ] && [ -z "$(ls -A "$LAB_WORK")" ] || fail "LAB_WORK must be an empty directory"
[ -e /dev/vhost-vsock ] || fail "no /dev/vhost-vsock; load the vhost_vsock module first"
for tool in qemu-system-x86_64 qemu-img genisoimage ssh ssh-keygen openssl python3; do
  command -v $tool >/dev/null || fail "$tool is missing"
done
python3 - <<'P' || fail "something on this host already listens on vsock port 1025 (the live agent?). Do not stop it; ask"
import socket
s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
s.bind((socket.VMADDR_CID_ANY, 1025)); s.listen(1)
P
python3 - "$LAB_CID" <<'P' || fail "context ID $LAB_CID is taken by another VM; set LAB_CID"
import fcntl, struct, sys
with open("/dev/vhost-vsock", "r+b", buffering=0) as f:
    fcntl.ioctl(f, 0xAF01)                                       # VHOST_SET_OWNER
    fcntl.ioctl(f, 0x4008AF60, struct.pack("Q", int(sys.argv[1])))  # VHOST_VSOCK_SET_GUEST_CID
P

pids=()
# For an emulated host only: more QEMU arguments, one a line.
extra=(); [ -z "${LAB_QEMU_ARGS:-}" ] || mapfile -t extra <<< "$LAB_QEMU_ARGS"
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; wait 2>/dev/null || true; }
trap cleanup EXIT
trap 'echo "LAB FAILED at line $LINENO of run.sh; see $LAB_WORK"' ERR

# ---- The VM's files.
cd "$LAB_WORK"
lab() { "$LAB_BIN" --testing-library swift-testing --filter "VMIdentityLab/$1" 2>&1; }
lab renderInstaller | tail -1
[ -s install.sh ] || fail "the test program did not write the installer"
echo subjectAltName=DNS:github.com > san
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj /CN=lab-ca 2>> openssl.log
openssl req -newkey rsa:2048 -nodes -keyout srv.key -out srv.csr -subj /CN=github.com 2>> openssl.log
openssl x509 -req -in srv.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -out srv.pem \
  -extfile san 2>> openssl.log
ssh-keygen -q -t ed25519 -N '' -f id
printf 'instance-id: %s\nlocal-hostname: vm-identity-lab\n' "$LAB_VM" > meta-data
python3 "$here/userdata.py" "$LAB_WORK"
genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data
qemu-img create -q -f qcow2 -b "$(realpath "$LAB_IMAGE")" -F qcow2 disk.qcow2 10G

python3 "$here/serve.py" "$here/www" "$LAB_WORK" > serve.log 2>&1 & pids+=($!)
for _ in $(seq 100); do [ -s port ] && break; sleep .1; done
ssh_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
cat > vmsh <<S
exec ssh -i $LAB_WORK/id -p $ssh_port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=${LAB_SSH_TIMEOUT:-5} -o BatchMode=yes -o LogLevel=ERROR root@127.0.0.1 "\$1"
S

# ---- Boot it, then run the two agent processes.
qemu-system-x86_64 -name vm-identity-lab -machine q35,accel="${LAB_ACCEL:-kvm}" -cpu "${LAB_CPU:-host}" -smp 2 -m 1536 \
  -drive file=disk.qcow2,if=virtio,cache=unsafe -drive file=seed.iso,if=virtio,format=raw,readonly=on \
  -netdev "user,id=n,restrict=on,hostfwd=tcp:127.0.0.1:$ssh_port-:22,guestfwd=tcp:10.0.2.100:443-cmd:python3 $here/relay.py $(cat port)" \
  -device virtio-net-pci,netdev=n -device "vhost-vsock-pci,guest-cid=$LAB_CID" \
  "${extra[@]}" -display none -serial file:console.log > qemu.log 2>&1 & pids+=($!)
sleep 2; kill -0 "${pids[-1]}" 2>/dev/null || { cat qemu.log; fail "QEMU did not start"; }

lab firstProcess | tee first.log
grep -q "PASSED FIRST" first.log && grep -q "Test run with 1 test.* passed" first.log || { echo "LAB FAILED; see $LAB_WORK"; exit 1; }
lab secondProcess | tee second.log
grep -q "PASSED ALL" second.log && grep -q "Test run with 1 test.* passed" second.log || { echo "LAB FAILED; see $LAB_WORK"; exit 1; }
echo "VM LAB PASSED"
