#!/bin/bash
# Runs inside the fleet container, which has a process list of its own:
#   fleet.sh start <first> <last> [per second] | stop | kill <first> <last> | mem | count
# The agents are the real binary in simulation mode, one process each.
B=/lab/state/bin/strato-agent; F=/lab/state/fleet
CPUS=(8 16 32); MEM=(16384 65536 131072); DISK=(256 512 1024)
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
case "$1" in
start)
  pause=$(perl -e "print 1/${4:-20}")
  for ((i = $2; i <= $3; i++)); do
    n=$(printf 'sim-%05d' "$i"); d=$F/$n; p=$(((i - 1) % 3)); mkdir -p "$d"; cd "$d" || exit 1
    cat >config.toml <<EOF
control_plane_url = "wss://control-plane:8443/agent/ws"
network_mode = "user"
log_level = "${AGENT_LOG_LEVEL:-warning}"
vm_storage_dir = "$d/vms"
volume_storage_dir = "$d/volumes"
image_cache_dir = "$d/images"
[spiffe]
enabled = true
trust_domain = "strato.local"
source_type = "files"
certificate_path = "/lab/state/certs/$n.pem"
private_key_path = "/lab/state/certs/$n.key"
trust_bundle_path = "/lab/state/certs/ca.pem"
[simulation]
enabled = true
cpu_cores = ${CPUS[$p]}
memory_mb = ${MEM[$p]}
disk_gb = ${DISK[$p]}
sandbox_log_interval_ms = 0
EOF
    setsid "$B" run --simulate --config-file config.toml --agent-id "$n" </dev/null >>agent.log 2>&1 &
    sleep "$pause"
  done ;;
stop) pkill -TERM -x strato-agent; for _ in $(seq 60); do pgrep -x strato-agent >/dev/null || exit 0; sleep .5; done; pkill -KILL -x strato-agent ;;
kill) for ((i = $2; i <= $3; i++)); do pkill -KILL -f -- "--agent-id $(printf 'sim-%05d' "$i")\$"; done ;;
count) pgrep -x strato-agent | wc -l ;;
mem) pgrep -x strato-agent | while read -r p; do cat /proc/$p/smaps_rollup; done | awk '/^Pss:/{n++;p+=$2} /^Private_Dirty/{d+=$2} END{printf "%d agents, Pss %.1f MiB, own %.1f MiB each\n", n, p/n/1024, d/n/1024}' ;;
esac
