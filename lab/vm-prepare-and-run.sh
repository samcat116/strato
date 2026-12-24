#!/usr/bin/env bash
# Usage, as root and after sandbox-prepare.sh: vm-prepare-and-run.sh WORK IMAGE
# Adds the VM test to the same build and runs vm/run.sh. Only the test program runs in a container (with the host's
# network namespace, which AF_VSOCK belongs to); QEMU runs on the host. Everything is written to WORK.
set -euo pipefail
lab="$(cd "$(dirname "$0")" && pwd)"
work="$(realpath "$1")"
image="$(realpath "$2")"
docker build -q --network host -t strato-lab-identity:vm - <<'D'
FROM strato-lab-identity:swift
RUN apt-get update -q && apt-get install -y -q openssh-client && rm -rf /var/lib/apt/lists/*
D
cp "$lab/vm/VMIdentityLab.swift" "$work/build/src/agent/Tests/StratoAgentSPIFFETests/"
docker run --rm --network host -v "$work/build:/build" strato-lab-identity:vm \
  sh -c 'swift build --package-path /build/src/agent --build-tests 2>&1 | tail -5'
rm -rf "$work/vm" && mkdir -p "$work/vm" "$lab/vm/www/lab"
cp "$work/rootfs/bin/client" "$lab/vm/www/lab/spiffe-client"
cat > "$work/vm-tests" <<W
#!/bin/sh
exec docker run --rm --name strato-lab-vm --privileged --network host -v "$work/build:/build:ro" -v "$work/vm:$work/vm" \\
  -e LAB_WORK -e LAB_VM -e LAB_CID -w /build/src/agent/.build/debug strato-lab-identity:vm \\
  ./StratoAgentSPIFFETests-test-runner "\$@"
W
chmod 755 "$work/vm-tests"
LAB_BIN="$work/vm-tests" LAB_IMAGE="$image" LAB_WORK="$work/vm" bash "$lab/vm/run.sh" 2>&1 | tee "$work/vm.log"
