#!/usr/bin/env bash
# Usage: sandbox-prepare.sh WORK (an empty folder outside any checkout). Reads /usr/local/bin/{firecracker,jailer} and
# the kernel in /var/lib/strato/sandbox/guest, and changes nothing outside WORK.
set -euo pipefail
src="$(cd "$(dirname "$0")/.." && pwd)"
work="$(realpath "$1")"
guest=/var/lib/strato/sandbox/guest
mkdir -p "$work"/{root/guest,rootfs/bin,out}
for d in dev etc proc root run sys tmp; do mkdir -p "$work/rootfs/$d"; done

docker build -q --network host -t strato-lab-identity:swift - <<'D'
FROM swift:6.4.0-noble
RUN apt-get update -q && apt-get install -y -q libjemalloc-dev libxml2-dev liblzma-dev zlib1g-dev pkg-config \
    libcurl4-openssl-dev iproute2 e2fsprogs procps busybox-static && rm -rf /var/lib/apt/lists/*
D

echo "== client and guest init"
docker run --rm --network host -v "$src/lab/client:/src:ro" -v "$work/rootfs/bin:/out" golang:1.26 \
  sh -c 'cp -r /src /tmp/c && cd /tmp/c && CGO_ENABLED=0 go build -mod=mod -trimpath -o /out/client .' &
client=$!
docker run --rm --network host -v "$src/sandbox-guest:/src:ro" -v "$work/root/guest:/out" rust:1-bookworm \
  sh -c 'apt-get update -q && apt-get install -y -q cpio musl-tools >/dev/null && cp -r /src /tmp/g &&
    bash /tmp/g/init/build-initramfs.sh x86_64 /out/initramfs-x86_64.cpio.gz' &
init=$!
wait $client
wait $init

echo "== kernel, binaries and disk image"
kernel="$(ls $guest/vmlinux-x86_64)"
install -m 0755 "$kernel" "$work/root/guest/vmlinux-x86_64"
install -m 0755 /usr/local/bin/firecracker /usr/local/bin/jailer "$work/root/"
docker run --rm -v "$work:/w" strato-lab-identity:swift sh -c 'cd /w && cp /bin/busybox rootfs/bin/busybox &&
  for a in sh ls cat; do ln -sf busybox rootfs/bin/$a; done && rm -f root/rootfs.ext4 &&
  mke2fs -q -t ext4 -d rootfs root/rootfs.ext4 128M'
python3 - "$work/root/guest" <<'P'
import hashlib, json, os, sys
d = sys.argv[1]
def info(name):
    data = open(os.path.join(d, name), "rb").read()
    return hashlib.sha256(data).hexdigest(), len(data)
k, i = info("vmlinux-x86_64"), info("initramfs-x86_64.cpio.gz")
json.dump({"schemaVersion": 2, "version": "lab", "gitSHA": "lab", "capabilities": ["network"], "artifacts": [{
    "arch": "x86_64", "kernel": "vmlinux-x86_64", "initramfs": "initramfs-x86_64.cpio.gz",
    "kernelSha256": k[0], "initramfsSha256": i[0], "kernelSize": k[1], "initramfsSize": i[1],
    "bootArgs": "console=ttyS0 reboot=k panic=1 pci=off"}]}, open(os.path.join(d, "guest.json"), "w"))
P

echo "== agent tests"
docker run --rm --network host -v "$src:/src:ro" -v "$work/out:/out" -v "$work/build:/build" strato-lab-identity:swift \
  sh -c 'mkdir -p /build/src && cp -r /src/agent /src/shared /src/SwiftFirecracker /build/src/ &&
    swift build --package-path /build/src/agent --build-tests 2>&1 | tail -5'
echo "PREPARED"
