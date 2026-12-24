#!/usr/bin/env bash
# Usage: sandbox-run.sh WORK (lifecycle|pauseCycles|suspension)
set -euo pipefail
work="$(realpath "$1")"
test="$2"
run="$work/run-$test"
[ ! -e "$run" ] || { echo "$run exists; use a fresh one" >&2; exit 2; }
mkdir -p "$run"/{sockets,sandboxes,images,jail}
docker run --rm --name "strato-lab-$test" --privileged --cgroupns=private --memory 6g --network none \
  -v "$work/root:/lab:ro" -v "$run:/labwork" -v "$work/build:/build:ro" \
  -e LAB_ROOT=/lab -e LAB_WORK=/labwork -e LAB_PAUSE=1 strato-lab-identity:swift bash -c '
    set -e
    ulimit -n 65535
    mkdir -p /sys/fs/cgroup/init /run/netns
    for p in $(cat /sys/fs/cgroup/cgroup.procs); do echo $p > /sys/fs/cgroup/init/cgroup.procs || true; done
    echo "+cpu +memory +pids +io +cpuset" > /sys/fs/cgroup/cgroup.subtree_control
    cd /build/src/agent/.build/debug
    set +e
    ./StratoAgentRuntimeTests-test-runner --testing-library swift-testing --filter "FirecrackerIdentityLab/'"$test"'"
    echo "EXIT $?"
    echo "left over in the container: $(ls /run/netns | wc -l) network namespaces, $(pgrep -c firecracker) firecracker processes"
  ' 2>&1 | tee "$work/$test.log"
