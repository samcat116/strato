#!/bin/bash
# setup.sh WORKDIR: build the guest and page server, and fetch the pinned test kernel.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); w=$1; mkdir -p "$w/root"
gcc -O2 -static -o "$w/handler" "$here/handler.c"
gcc -O2 -static -o "$w/root/init" "$here/init.c"
mkdir -p "$w/root/dev"
(cd "$w/root" && printf '.\ninit\ndev\n' | cpio -o -H newc --quiet >"$w/guest.cpio")
curl -fsSL -o "$w/vmlinux" https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.15/x86_64/vmlinux-6.1.155
echo "e20e46d0c36c55c0d1014eb20576171b3f3d922260d9f792017aeff53af3d4f2  $w/vmlinux" | sha256sum -c -
